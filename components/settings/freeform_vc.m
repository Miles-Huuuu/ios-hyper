/* SPDX-License-Identifier: MPL-2.0 */
/*
 * freeform_vc.m -- Settings > Xiaomi > Floating Window (Flyme-style Floating Window & Fan Dock).
 *
 * Zero QuartzCore dependency (UIKit only). Supports dynamic Chinese / English switching
 * following the system preferred language. Diagnostics & testing live exclusively in
 * Settings > Xiaomi > Diagnostics & Logs > Freeform.
 */
#import "freeform_vc.h"
#import "freeform_shared.h"

#import <objc/message.h>
#import <objc/runtime.h>
#include <notify.h>
#include <math.h>
#include <unistd.h>

static inline BOOL
hk_ff_is_zh(void)
{
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
}

/* Crisp iOS Settings-style 28x28 rounded SF Symbol badge (pure UIKit, no QuartzCore). */
static UIImage *
hk_ff_icon_badge(NSString *symbolName, UIColor *bgColor)
{
	CGSize sz = CGSizeMake(28.0, 28.0);
	UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:sz];
	return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
		(void)ctx;
		UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, sz.width, sz.height)
		                                              cornerRadius:7.0];
		[bgColor setFill];
		[bg fill];

		UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
		    configurationWithPointSize:14.5 weight:UIImageSymbolWeightSemibold];
		UIImage *sym = [UIImage systemImageNamed:symbolName withConfiguration:cfg];
		if (sym) {
			sym = [sym imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
			CGSize isz = sym.size;
			CGRect ir = CGRectMake(round((sz.width - isz.width) * 0.5),
			                       round((sz.height - isz.height) * 0.5),
			                       isz.width, isz.height);
			[sym drawInRect:ir];
		}
	}];
}

/* r116: Pure-UIKit iOS 27 Liquid Glass cell styling (zero QuartzCore dependency).
 * UIGlassEffect is iOS 26+; resolve it dynamically so older SDK links stay valid. */
static UIVisualEffect *
hk_ff_glass_effect(void)
{
	Class glassCls = objc_getClass("UIGlassEffect");
	if (glassCls != Nil) {
		@try {
			SEL styleSel = sel_registerName("effectWithStyle:");
			if ([glassCls respondsToSelector:styleSel]) {
				id eff = ((id (*)(Class, SEL, NSInteger))objc_msgSend)(glassCls, styleSel, (NSInteger)0);
				if ([eff isKindOfClass:[UIVisualEffect class]]) return (UIVisualEffect *)eff;
			}
			SEL effSel = sel_registerName("effect");
			if ([glassCls respondsToSelector:effSel]) {
				id eff = ((id (*)(Class, SEL))objc_msgSend)(glassCls, effSel);
				if ([eff isKindOfClass:[UIVisualEffect class]]) return (UIVisualEffect *)eff;
			}
		} @catch (NSException *ex) { (void)ex; }
	}
	return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
}

static void
hk_ff_apply_glass_cell(UITableViewCell *cell)
{
	if (!cell) return;
	cell.backgroundColor = UIColor.clearColor;
	cell.contentView.backgroundColor = UIColor.clearColor;
	if (@available(iOS 14.0, *)) {
		UIBackgroundConfiguration *bg = [UIBackgroundConfiguration listGroupedCellConfiguration];
		bg.visualEffect = hk_ff_glass_effect();
		bg.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
			return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
			    ? [UIColor colorWithWhite:1.0 alpha:0.07]
			    : [UIColor colorWithWhite:1.0 alpha:0.52];
		}];
		bg.strokeColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
			return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
			    ? [UIColor colorWithWhite:1.0 alpha:0.16]
			    : [UIColor colorWithWhite:1.0 alpha:0.78];
		}];
		bg.strokeWidth = 0.5;
		cell.backgroundConfiguration = bg;
	} else {
		UIVisualEffectView *vev = [[UIVisualEffectView alloc] initWithEffect:hk_ff_glass_effect()];
		cell.backgroundView = vev;
	}
}

/* r116: soft tinted backdrop so glass cells have real depth while scrolling.
 * Pure UIKit/CoreGraphics drawing, no QuartzCore layer objects. */
static UIImage *
hk_ff_glass_backdrop_image(CGSize size, BOOL dark)
{
	UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size];
	return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
		(void)ctx;
		CGContextRef cg = UIGraphicsGetCurrentContext();
		if (!cg) return;
		UIColor *top = dark ? [UIColor colorWithRed:0.055 green:0.075 blue:0.13 alpha:1.0]
		                    : [UIColor colorWithRed:0.90 green:0.94 blue:0.99 alpha:1.0];
		UIColor *bot = dark ? [UIColor colorWithRed:0.10 green:0.12 blue:0.20 alpha:1.0]
		                    : [UIColor colorWithRed:0.96 green:0.97 blue:1.00 alpha:1.0];
		CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
		CGFloat locs[2] = { 0.0, 1.0 };
		CGColorRef cols[2] = { top.CGColor, bot.CGColor };
		CFArrayRef arr = CFArrayCreate(NULL, (const void **)cols, 2, &kCFTypeArrayCallBacks);
		CGGradientRef grad = CGGradientCreateWithColors(cs, arr, locs);
		if (grad) {
			CGContextDrawLinearGradient(cg, grad, CGPointMake(0, 0), CGPointMake(0, size.height), 0);
			CGGradientRelease(grad);
		}
		if (arr) CFRelease(arr);
		if (cs) CGColorSpaceRelease(cs);
	}];
}

/* ---------- Refined Vector Illustration Header View ---------- */

@interface HKFreeformHeroView : UIView
- (void)updateLanguage:(BOOL)zh;
@end

@implementation HKFreeformHeroView {
	BOOL _zh;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super initWithFrame:CGRectMake(0, 0, 390, 162)];
	if (self) {
		_zh = zh;
		self.backgroundColor = UIColor.clearColor;
		self.contentMode = UIViewContentModeRedraw;
	}
	return self;
}

- (void)updateLanguage:(BOOL)zh
{
	if (_zh != zh) {
		_zh = zh;
		[self setNeedsDisplay];
	}
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection
{
	[super traitCollectionDidChange:previousTraitCollection];
	[self setNeedsDisplay];
}

- (void)drawPillLabel:(NSString *)text
               center:(CGPoint)center
                 dark:(BOOL)dark
               accent:(UIColor *)accent
{
	UIFont *font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
	NSDictionary *attrs = @{
		NSFontAttributeName: font,
		NSForegroundColorAttributeName: dark ? [UIColor colorWithWhite:0.90 alpha:1] : [UIColor colorWithWhite:0.22 alpha:1]
	};
	CGSize ts = [text sizeWithAttributes:attrs];
	CGFloat px = 10.0, py = 5.0;
	CGRect r = CGRectMake(round(center.x - ts.width * 0.5 - px),
	                      round(center.y - ts.height * 0.5 - py),
	                      round(ts.width + px * 2.0),
	                      round(ts.height + py * 2.0));
	UIBezierPath *pill = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:r.size.height * 0.5];
	[(dark ? [UIColor colorWithWhite:0.22 alpha:0.92] : [UIColor colorWithWhite:1.0 alpha:0.92]) setFill];
	[pill fill];
	pill.lineWidth = 0.75;
	[[accent colorWithAlphaComponent:(dark ? 0.38 : 0.25)] setStroke];
	[pill stroke];
	[text drawAtPoint:CGPointMake(r.origin.x + px, r.origin.y + py) withAttributes:attrs];
}

- (void)drawRect:(CGRect)rect
{
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (!ctx) return;

	BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
	UIColor *accent = UIColor.systemBlueColor;
	UIColor *cardBg = dark ? [UIColor colorWithRed:0.11 green:0.12 blue:0.14 alpha:1.0]
	                       : UIColor.secondarySystemGroupedBackgroundColor;
	UIColor *cardBorder = dark ? [UIColor colorWithWhite:1.0 alpha:0.08]
	                           : [UIColor colorWithWhite:0.0 alpha:0.06];

	/* Inset grouped rounded hero card */
	CGRect card = CGRectInset(rect, 16.0, 10.0);
	card.origin.y += 4.0;
	card.size.height -= 4.0;
	UIBezierPath *cardPath = [UIBezierPath bezierPathWithRoundedRect:card cornerRadius:18.0];
	[cardBg setFill];
	[cardPath fill];

	/* Subtle soft glow inside card behind phone */
	CGContextSaveGState(ctx);
	[cardPath addClip];
	CGPoint gCenter = CGPointMake(CGRectGetMidX(card), CGRectGetMidY(card) + 8.0);
	CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
	NSArray *gColors = @[
		(__bridge id)[[accent colorWithAlphaComponent:(dark ? 0.20 : 0.12)] CGColor],
		(__bridge id)[[accent colorWithAlphaComponent:0.0] CGColor],
	];
	CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)gColors, NULL);
	if (grad) {
		CGContextDrawRadialGradient(ctx, grad, gCenter, 8.0, gCenter, MAX(card.size.width * 0.42, 120.0), 0);
		CGGradientRelease(grad);
	}
	CGColorSpaceRelease(cs);
	CGContextRestoreGState(ctx);

	cardPath.lineWidth = 1.0;
	[cardBorder setStroke];
	[cardPath stroke];

	/* Phone silhouette centered */
	CGFloat pw = 76.0, ph = 118.0;
	CGRect phone = CGRectMake(round(CGRectGetMidX(card) - pw * 0.5),
	                          round(CGRectGetMidY(card) - ph * 0.5),
	                          pw, ph);
	UIBezierPath *body = [UIBezierPath bezierPathWithRoundedRect:phone cornerRadius:15.0];
	[(dark ? [UIColor colorWithWhite:0.07 alpha:1] : [UIColor colorWithWhite:0.96 alpha:1]) setFill];
	[body fill];
	body.lineWidth = 2.0;
	[(dark ? [UIColor colorWithWhite:0.34 alpha:1] : [UIColor colorWithWhite:0.78 alpha:1]) setStroke];
	[body stroke];

	/* Dynamic Island pill */
	CGRect di = CGRectMake(round(CGRectGetMidX(phone) - 10.0), phone.origin.y + 5.5, 20.0, 4.8);
	[(dark ? [UIColor colorWithWhite:0.02 alpha:1] : [UIColor colorWithWhite:0.18 alpha:1]) setFill];
	[[UIBezierPath bezierPathWithRoundedRect:di cornerRadius:2.4] fill];

	/* Floating mini-window inside phone */
	CGRect win = CGRectMake(phone.origin.x + 11.0, phone.origin.y + 18.0, 46.0, 58.0);
	UIBezierPath *winPath = [UIBezierPath bezierPathWithRoundedRect:win cornerRadius:8.0];
	CGContextSaveGState(ctx);
	CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3), 6,
	                            [[UIColor.blackColor colorWithAlphaComponent:(dark ? 0.55 : 0.16)] CGColor]);
	[(dark ? [UIColor colorWithRed:0.18 green:0.20 blue:0.24 alpha:1.0] : UIColor.whiteColor) setFill];
	[winPath fill];
	CGContextRestoreGState(ctx);

	[accent setStroke];
	winPath.lineWidth = 1.4;
	[winPath stroke];

	/* Grabber bar + skeleton rows inside floating window */
	[[accent colorWithAlphaComponent:0.85] setFill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(CGRectGetMidX(win) - 7.5, win.origin.y + 4.0, 15.0, 2.2)
	                            cornerRadius:1.1] fill];

	UIColor *skel = dark ? [UIColor colorWithWhite:0.42 alpha:0.85] : [UIColor colorWithWhite:0.86 alpha:1.0];
	[skel setFill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 5.5, win.origin.y + 13.0, 35.0, 6.5) cornerRadius:2.5] fill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 5.5, win.origin.y + 23.5, 25.0, 4.5) cornerRadius:2.2] fill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(win.origin.x + 5.5, win.origin.y + 32.0, 31.0, 4.5) cornerRadius:2.2] fill];

	/* Bottom bar indicator inside floating window */
	[(dark ? [UIColor colorWithWhite:0.65 alpha:0.6] : [UIColor colorWithWhite:0.60 alpha:0.55]) setFill];
	[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(CGRectGetMidX(win) - 8.0, CGRectGetMaxY(win) - 5.5, 16.0, 2.0)
	                            cornerRadius:1.0] fill];

	/* Bottom-right glowing Fan Dock arc + dots */
	CGPoint anchor = CGPointMake(CGRectGetMaxX(phone) - 4.0, CGRectGetMaxY(phone) - 4.0);
	UIBezierPath *arc = [UIBezierPath bezierPathWithArcCenter:anchor radius:29.0
	                                               startAngle:(CGFloat)(M_PI + 0.16)
	                                                 endAngle:(CGFloat)(M_PI * 1.5 - 0.16)
	                                                clockwise:YES];
	arc.lineWidth = 7.5;
	arc.lineCapStyle = kCGLineCapRound;
	[[accent colorWithAlphaComponent:(dark ? 0.30 : 0.20)] setStroke];
	[arc stroke];

	for (int i = 0; i < 4; i++) {
		double deg = 18.0 + i * 18.0;
		double rad = deg * (M_PI / 180.0);
		CGFloat dx = anchor.x - 29.0 * (CGFloat)cos(rad);
		CGFloat dy = anchor.y - 29.0 * (CGFloat)sin(rad);
		UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(dx - 3.2, dy - 3.2, 6.4, 6.4)];
		[[accent colorWithAlphaComponent:(0.58 + 0.13 * i)] setFill];
		[dot fill];
	}

	/* Inward swipe gesture arrow */
	UIBezierPath *arrow = [UIBezierPath bezierPath];
	[arrow moveToPoint:CGPointMake(CGRectGetMaxX(phone) - 5.0, CGRectGetMaxY(phone) - 5.0)];
	[arrow addLineToPoint:CGPointMake(CGRectGetMaxX(phone) - 16.0, CGRectGetMaxY(phone) - 16.0)];
	arrow.lineWidth = 1.8;
	arrow.lineCapStyle = kCGLineCapRound;
	[accent setStroke];
	[arrow stroke];

	/* Subtle bilingual callout pills flanking the phone */
	CGFloat leftMid = (card.origin.x + phone.origin.x) * 0.5;
	CGFloat rightMid = (CGRectGetMaxX(phone) + CGRectGetMaxX(card)) * 0.5;
	if (phone.origin.x - card.origin.x >= 72.0) {
		[self drawPillLabel:_zh ? @"自由小窗" : @"Freeform"
		             center:CGPointMake(leftMid, phone.origin.y + 42.0)
		               dark:dark
		             accent:accent];
		[self drawPillLabel:_zh ? @"贴边挂起" : @"Mini Dock"
		             center:CGPointMake(leftMid, phone.origin.y + 82.0)
		               dark:dark
		             accent:accent];
		[self drawPillLabel:_zh ? @"底角内滑" : @"Corner Swipe"
		             center:CGPointMake(rightMid, phone.origin.y + 82.0)
		               dark:dark
		             accent:accent];
		[self drawPillLabel:_zh ? @"扇形快捷" : @"Fan Dock"
		             center:CGPointMake(rightMid, phone.origin.y + 42.0)
		               dark:dark
		             accent:accent];
	}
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
	self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
	self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
	NSMutableDictionary *prefs = hk_freeform_load_prefs();
	NSArray *saved = prefs[@"fanApps"];
	_selected = [saved isKindOfClass:[NSArray class]] ? [saved mutableCopy] : [hk_freeform_default_fan_apps() mutableCopy];
	self.navigationItem.rightBarButtonItem = self.editButtonItem;
	[self loadInstalledApps];
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	_zh = hk_ff_is_zh();
	self.title = _zh ? @"扇形快捷应用" : @"Fan Dock Apps";
	[self.tableView reloadData];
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
	/* r115: built-in URL-scheme shortcuts are add-able slots alongside installed apps.
	 * Names are refreshed here so they follow a runtime Chinese/English switch. */
	NSDictionary<NSString *, NSDictionary *> *shortcuts = hk_freeform_shortcut_items();
	for (NSString *key in shortcuts) {
		NSDictionary *item = shortcuts[key];
		_nameByBid[key] = _zh ? (item[@"zh"] ?: key) : (item[@"en"] ?: key);
	}
	/* r116: keep the shortcut actions grouped at the top of the add list so they
	 * are findable among hundreds of installed applications. */
	NSMutableArray<NSArray<NSString *> *> *scList = [NSMutableArray array];
	NSMutableArray<NSArray<NSString *> *> *appList = [NSMutableArray array];
	for (NSString *bid in _nameByBid) {
		if ([_selected containsObject:bid]) continue;
		NSArray<NSString *> *row = @[ _nameByBid[bid], bid ];
		if ([bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]) [scList addObject:row];
		else [appList addObject:row];
	}
	[scList sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
		return [a[0] localizedStandardCompare:b[0]];
	}];
	[appList sortUsingComparator:^NSComparisonResult(NSArray<NSString *> *a, NSArray<NSString *> *b) {
		return [a[0] localizedStandardCompare:b[0]];
	}];
	[scList addObjectsFromArray:appList];
	_unselectedApps = scList;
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
		    ? [NSString stringWithFormat:@"已选扇形槽位（%lu / %d）",
		        (unsigned long)_selected.count, HK_FREEFORM_MAX_FAN_APPS]
		    : [NSString stringWithFormat:@"Fan Dock Slots (%lu / %d)",
		        (unsigned long)_selected.count, HK_FREEFORM_MAX_FAN_APPS];
	}
	return _zh ? @"快捷功能与可添加的应用" : @"Shortcuts & Available Apps";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return _zh
		    ? @"点击右上角“编辑”可拖动调整顺序（从下至上排列）；轻点已选行可移出。"
		    : @"Tap Edit to drag and reorder along the arc (bottom to top); tap a selected row to remove.";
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
		NSString *shown = [bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]
		    ? (hk_freeform_shortcut_items()[bid][@"url"] ?: bid) : bid;
		cell.detailTextLabel.text = _zh
		    ? [NSString stringWithFormat:@"槽位 #%ld · %@", (long)(indexPath.row + 1), shown]
		    : [NSString stringWithFormat:@"Slot #%ld · %@", (long)(indexPath.row + 1), shown];
		cell.accessoryType = UITableViewCellAccessoryCheckmark;
	} else {
		NSArray<NSString *> *entry = _unselectedApps[(NSUInteger)indexPath.row];
		name = entry[0];
		bid = entry[1];
		cell.detailTextLabel.text = [bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]
		    ? (hk_freeform_shortcut_items()[bid][@"url"] ?: bid) : bid;
		cell.accessoryType = UITableViewCellAccessoryNone;
	}
	cell.textLabel.text = name;
	cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
	cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
	cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCaption1];

	cell.imageView.tintColor = nil;
	if ([bid hasPrefix:HK_FREEFORM_SHORTCUT_PREFIX]) {
		NSDictionary *sc = hk_freeform_shortcut_items()[bid];
		UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration
		    configurationWithPointSize:20.0 weight:UIImageSymbolWeightSemibold];
		cell.imageView.image = [UIImage systemImageNamed:(sc[@"symbol"] ?: @"link") withConfiguration:cfg];
		cell.imageView.tintColor = UIColor.systemBlueColor;
	} else {
		SEL iconSel = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
		cell.imageView.image = [UIImage respondsToSelector:iconSel]
		    ? ((UIImage *(*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, iconSel, bid, 0, UIScreen.mainScreen.scale)
		    : nil;
	}
	hk_ff_apply_glass_cell(cell); /* r116: iOS 27 glass cell */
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

/* ---------- Main Settings > Xiaomi > Floating Window Controller ---------- */

typedef NS_ENUM(NSInteger, HKFFSection) {
	HKFFSecMaster   = 0,
	HKFFSecTrigger  = 1,
	HKFFSecWindow   = 2,
	HKFFSecCount
};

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
	HKFFWinCount /* r116: switcher registration is now hidden & always on */
};

@implementation HKFreeformPrefsController {
	BOOL _zh;
	NSMutableDictionary *_prefs;
	HKFreeformHeroView *_hero;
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
	/* r116: keep an opaque view background for smooth swipe-back pops, but make the
	 * table itself transparent over a soft tinted gradient so glass cells read through. */
	self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
	self.tableView.backgroundColor = UIColor.clearColor;
	BOOL dark = (self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
	UIImageView *bd = [[UIImageView alloc] initWithImage:hk_ff_glass_backdrop_image(UIScreen.mainScreen.bounds.size, dark)];
	bd.contentMode = UIViewContentModeScaleToFill;
	self.tableView.backgroundView = bd;
	self.tableView.accessibilityIdentifier = @"r116-glass-prefs";
	self.tableView.separatorInset = UIEdgeInsetsMake(0, 56, 0, 0);
	if (@available(iOS 15.0, *)) {
		self.tableView.sectionHeaderTopPadding = 12.0;
	}
	_hero = [[HKFreeformHeroView alloc] initWithChinese:_zh];
	self.tableView.tableHeaderView = _hero;
	NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
	[nc addObserver:self selector:@selector(onAppInactive) name:UIApplicationWillResignActiveNotification object:nil];
	[nc addObserver:self selector:@selector(onAppInactive) name:UIApplicationDidEnterBackgroundNotification object:nil];
	[nc addObserver:self selector:@selector(onAppActive) name:UIApplicationDidBecomeActiveNotification object:nil];
}

- (void)dealloc
{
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
	_zh = hk_ff_is_zh();
	self.title = _zh ? @"小窗" : @"Floating Window";
	[_hero updateLanguage:_zh];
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
	if ([key isEqualToString:@"defaultScale"] || [key isEqualToString:@"contentAspectMode"]) {
		unlink(HK_FREEFORM_STATE_PATH.UTF8String);
	}
	/* r115: grey out every row below the master switch as soon as it is turned off.
	 * Section 0 is deliberately not reloaded so the switch animation is not interrupted. */
	if ([key isEqualToString:@"enabled"] && HKFFSecCount > 1) {
		[self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(1, HKFFSecCount - 1)]
		             withRowAnimation:UITableViewRowAnimationNone];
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

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (indexPath.section == HKFFSecMaster) return 52.0;
	if ([self isSegRowAtIndexPath:indexPath]) return 84.0;
	return 48.0;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return 1;
	case HKFFSecTrigger: return HKFFTrigCount;
	case HKFFSecWindow:  return HKFFWinCount;
	default:             return 0;
	}
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	switch (section) {
	case HKFFSecMaster:  return nil;
	case HKFFSecTrigger: return _zh ? @"底角呼出手势" : @"Bottom-Corner Trigger";
	case HKFFSecWindow:  return _zh ? @"尺寸与交互" : @"Window Size & Behavior";
	default:             return nil;
	}
}

/* r115: the explanatory footer under the master switch was removed per user request. */
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	(void)section;
	return nil;
}

- (UISwitch *)makeSwitchForKey:(NSString *)key
{
	UISwitch *sw = [UISwitch new];
	sw.onTintColor = UIColor.systemBlueColor;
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

- (UITableViewCell *)rowCellWithTitle:(NSString *)title
                           symbolName:(NSString *)symbolName
                           badgeColor:(UIColor *)badgeColor
                               detail:(NSString *)detail
                         isDisclosure:(BOOL)isDisclosure
                            switchKey:(NSString *)switchKey
                               isBold:(BOOL)isBold
{
	/* r110: never use UITableViewCell.imageView — share the exact same leading=16pt,
	 * 28x28pt icon badge + 12pt spacing geometry as segCellWithTitle: so EVERY icon
	 * sits on a single crisp vertical axis across all sections and row types. */
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
	cell.selectionStyle = isDisclosure ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
	cell.separatorInset = UIEdgeInsetsMake(0, 56, 0, 0);

	UIImageView *iv = [[UIImageView alloc] initWithImage:hk_ff_icon_badge(symbolName, badgeColor)];
	iv.contentMode = UIViewContentModeScaleAspectFit;
	iv.translatesAutoresizingMaskIntoConstraints = NO;
	[iv.widthAnchor constraintEqualToConstant:28.0].active = YES;
	[iv.heightAnchor constraintEqualToConstant:28.0].active = YES;

	UILabel *lbl = [UILabel new];
	lbl.text = title;
	lbl.font = isBold
	    ? [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold]
	    : [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
	lbl.textColor = UIColor.labelColor;
	lbl.numberOfLines = 1;
	lbl.adjustsFontSizeToFitWidth = YES;
	lbl.minimumScaleFactor = 0.85;
	[lbl setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
	[lbl setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

	NSMutableArray<UIView *> *arranged = [NSMutableArray arrayWithObjects:iv, lbl, nil];
	if (detail.length > 0) {
		UILabel *det = [UILabel new];
		det.text = detail;
		det.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
		det.textColor = UIColor.secondaryLabelColor;
		det.textAlignment = NSTextAlignmentRight;
		[det setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
		[det setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
		[arranged addObject:det];
	}

	UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:arranged];
	row.axis = UILayoutConstraintAxisHorizontal;
	row.alignment = UIStackViewAlignmentCenter;
	row.spacing = 12.0;
	row.translatesAutoresizingMaskIntoConstraints = NO;
	[cell.contentView addSubview:row];

	if (switchKey.length > 0) {
		cell.accessoryView = [self makeSwitchForKey:switchKey];
	} else if (isDisclosure) {
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
	}

	CGFloat trailingPad = (switchKey.length > 0 || isDisclosure) ? 8.0 : 16.0;
	[NSLayoutConstraint activateConstraints:@[
		[row.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
		[row.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-trailingPad],
		[row.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8.0],
		[row.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8.0],
	]];
	hk_ff_apply_glass_cell(cell); /* r116: iOS 27 glass cell */
	return cell;
}

- (UITableViewCell *)segCellWithTitle:(NSString *)title
                           symbolName:(NSString *)symbolName
                           badgeColor:(UIColor *)badgeColor
                                  seg:(UISegmentedControl *)seg
{
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	cell.separatorInset = UIEdgeInsetsMake(0, 56, 0, 0);

	UIImageView *iv = [[UIImageView alloc] initWithImage:hk_ff_icon_badge(symbolName, badgeColor)];
	iv.translatesAutoresizingMaskIntoConstraints = NO;
	[iv.widthAnchor constraintEqualToConstant:28.0].active = YES;
	[iv.heightAnchor constraintEqualToConstant:28.0].active = YES;

	UILabel *lbl = [UILabel new];
	lbl.text = title;
	lbl.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
	lbl.textColor = UIColor.labelColor;
	lbl.adjustsFontSizeToFitWidth = YES;
	lbl.minimumScaleFactor = 0.85;

	UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[ iv, lbl ]];
	topRow.axis = UILayoutConstraintAxisHorizontal;
	topRow.alignment = UIStackViewAlignmentCenter;
	topRow.spacing = 12.0;

	UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ topRow, seg ]];
	stack.axis = UILayoutConstraintAxisVertical;
	stack.spacing = 9.0;
	stack.translatesAutoresizingMaskIntoConstraints = NO;
	[cell.contentView addSubview:stack];

	[NSLayoutConstraint activateConstraints:@[
		[stack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
		[stack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
		[stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
		[stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
		[seg.heightAnchor constraintEqualToConstant:32.0],
	]];
	hk_ff_apply_glass_cell(cell); /* r116: iOS 27 glass cell */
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
			return [self segCellWithTitle:_zh ? @"底部呼出范围" : @"Corner Trigger Range"
			                   symbolName:@"hand.draw.fill"
			                   badgeColor:UIColor.systemTealColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecTrigger && indexPath.row == HKFFTrigFanIconSize) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"小" : @"Small", _zh ? @"中" : @"Medium", _zh ? @"大" : @"Large" ]
			                                   values:@[ @34, @40, @46 ]
			                                      key:@"fanIconSizePt"
			                                  current:[_prefs[@"fanIconSizePt"] integerValue]];
			return [self segCellWithTitle:_zh ? @"扇形图标大小" : @"Fan Icon Size"
			                   symbolName:@"circle.grid.3x3.fill"
			                   badgeColor:UIColor.systemPurpleColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinScale) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"小" : @"Small", _zh ? @"中" : @"Medium", _zh ? @"大" : @"Large" ]
			                                   values:@[ @(HKFreeformScaleCompact), @(HKFreeformScaleStandard), @(HKFreeformScaleLarge) ]
			                                      key:@"defaultScale"
			                                  current:[_prefs[@"defaultScale"] integerValue]];
			return [self segCellWithTitle:_zh ? @"默认小窗宽度" : @"Default Window Width"
			                   symbolName:@"arrow.up.left.and.arrow.down.right"
			                   badgeColor:UIColor.systemBlueColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinAspect) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[ @"5:7", @"4:6" ]
			                                   values:@[ @(HKFreeformAspect5x7), @(HKFreeformAspect4x6) ]
			                                      key:@"contentAspectMode"
			                                  current:[_prefs[@"contentAspectMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"内容比例（高:宽）" : @"Content Aspect (H:W)"
			                   symbolName:@"aspectratio.fill"
			                   badgeColor:UIColor.systemCyanColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinHomeBarMode) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"贴边隐藏" : @"Edge Hide", _zh ? @"挂起" : @"Hang", _zh ? @"直接关闭" : @"Close" ]
			                                   values:@[ @(HKFreeformHomeInterruptHide), @(HKFreeformHomeInterruptHang), @(HKFreeformHomeInterruptClose) ]
			                                      key:@"homeBarInterruptMode"
			                                  current:[_prefs[@"homeBarInterruptMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"小白条上滑打断" : @"Home Bar Interrupt"
			                   symbolName:@"rectangle.bottomthird.inset.filled"
			                   badgeColor:UIColor.systemIndigoColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinTapOutside) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"关闭" : @"Close", _zh ? @"挂起" : @"Hang", _zh ? @"无操作" : @"None" ]
			                                   values:@[ @(HKFreeformTapOutsideClose), @(HKFreeformTapOutsideHang), @(HKFreeformTapOutsideIgnore) ]
			                                      key:@"tapOutsideMode"
			                                  current:[_prefs[@"tapOutsideMode"] integerValue]];
			return [self segCellWithTitle:_zh ? @"点击小窗外空白处" : @"Tap Outside Window"
			                   symbolName:@"hand.tap.fill"
			                   badgeColor:UIColor.systemOrangeColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinHaptics) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"关闭" : @"Off", _zh ? @"轻柔" : @"Light", _zh ? @"适中" : @"Medium", _zh ? @"清脆" : @"Crisp" ]
			                                   values:@[ @(HKFreeformHapticOff), @(HKFreeformHapticLight), @(HKFreeformHapticMedium), @(HKFreeformHapticCrisp) ]
			                                      key:@"hapticStrength"
			                                  current:[_prefs[@"hapticStrength"] integerValue]];
			return [self segCellWithTitle:_zh ? @"触感反馈" : @"Haptic Feedback"
			                   symbolName:@"iphone.radiowaves.left.and.right"
			                   badgeColor:UIColor.systemPinkColor
			                          seg:seg];
		}
		if (indexPath.section == HKFFSecWindow && indexPath.row == HKFFWinMultiMode) {
			HKFFPrefSeg *seg = [self makeSegWithItems:@[
				_zh ? @"单活+多挂" : @"1 Active", _zh ? @"双窗并行" : @"2 Active" ]
			                                   values:@[ @1, @2 ]
			                                      key:@"maxNormalWindows"
			                                  current:[_prefs[@"maxNormalWindows"] integerValue]];
			return [self segCellWithTitle:_zh ? @"多小窗并发" : @"Concurrent Windows"
			                   symbolName:@"square.stack.3d.up.fill"
			                   badgeColor:UIColor.systemIndigoColor
			                          seg:seg];
		}
	}

	if (indexPath.section == HKFFSecMaster) {
		return [self rowCellWithTitle:_zh ? @"启用小窗模式" : @"Enable Floating Window"
		                   symbolName:@"rectangle.on.rectangle.fill"
		                   badgeColor:UIColor.systemBlueColor
		                       detail:nil
		                 isDisclosure:NO
		                    switchKey:@"enabled"
		                       isBold:YES];
	}

	if (indexPath.section == HKFFSecTrigger) {
		switch ((HKFFTrigRow)indexPath.row) {
		case HKFFTrigRight:
			return [self rowCellWithTitle:_zh ? @"右下角内滑呼出" : @"Bottom-Right Corner Swipe"
			                   symbolName:@"arrow.up.left.circle.fill"
			                   badgeColor:UIColor.systemBlueColor
			                       detail:nil
			                 isDisclosure:NO
			                    switchKey:@"bottomRightTrigger"
			                       isBold:NO];
		case HKFFTrigLeft:
			return [self rowCellWithTitle:_zh ? @"左下角内滑呼出" : @"Bottom-Left Corner Swipe"
			                   symbolName:@"arrow.up.right.circle.fill"
			                   badgeColor:UIColor.systemBlueColor
			                       detail:nil
			                 isDisclosure:NO
			                    switchKey:@"bottomLeftTrigger"
			                       isBold:NO];
		case HKFFTrigFanApps: {
			NSArray *apps = _prefs[@"fanApps"];
			NSString *det = [NSString stringWithFormat:@"%lu / %d", (unsigned long)apps.count, HK_FREEFORM_MAX_FAN_APPS];
			return [self rowCellWithTitle:_zh ? @"扇形快捷应用" : @"Fan Dock Apps"
			                   symbolName:@"square.grid.2x2.fill"
			                   badgeColor:UIColor.systemOrangeColor
			                       detail:det
			                 isDisclosure:YES
			                    switchKey:nil
			                       isBold:NO];
		}
		default:
			break;
		}
	}

	if (indexPath.section == HKFFSecWindow) {
		switch ((HKFFWinRow)indexPath.row) {
		case HKFFWinEdgeDock:
			return [self rowCellWithTitle:_zh ? @"允许贴边迷你挂起" : @"Edge Mini-Dock"
			                   symbolName:@"sidebar.right"
			                   badgeColor:UIColor.systemGreenColor
			                       detail:nil
			                 isDisclosure:NO
			                    switchKey:@"edgeDockEnabled"
			                       isBold:NO];
		case HKFFWinAvoidLandscape:
			return [self rowCellWithTitle:_zh ? @"横屏防误触" : @"Suppress in Landscape"
			                   symbolName:@"rectangle.landscape.rotate"
			                   badgeColor:UIColor.systemRedColor
			                       detail:nil
			                 isDisclosure:NO
			                    switchKey:@"avoidLandscape"
			                       isBold:NO];
		default:
			break;
		}
	}

	return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}

/* r115: master switch OFF -> every setting row below is dimmed and non-interactive.
 * Walk the subview tree so both accessoryView switches and nested segmented controls are covered,
 * without depending on QuartzCore (make check requires tweak_prefs.m to build without it). */
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (indexPath.section == HKFFSecMaster) return;
	BOOL on = [_prefs[@"enabled"] boolValue];
	cell.userInteractionEnabled = on;
	cell.contentView.alpha = on ? 1.0 : 0.42;
	if (!on) cell.selectionStyle = UITableViewCellSelectionStyleNone;
	NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:cell.contentView];
	if (cell.accessoryView) [stack addObject:cell.accessoryView];
	while (stack.count > 0) {
		UIView *v = stack.lastObject;
		[stack removeLastObject];
		if ([v isKindOfClass:[UISwitch class]]) ((UISwitch *)v).enabled = on;
		else if ([v isKindOfClass:[UISegmentedControl class]]) ((UISegmentedControl *)v).enabled = on;
		[stack addObjectsFromArray:v.subviews];
	}
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section != HKFFSecMaster && ![_prefs[@"enabled"] boolValue]) return;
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
	}
}
@end
