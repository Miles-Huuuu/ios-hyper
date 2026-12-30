/* SPDX-License-Identifier: MIT */
/*
 * respring_module.m -- Control Center one-tap Respring button.
 *
 * Built by darwin/userland/root26-darwin.sh into /hakios/lib/ControlCenter/Bundles/RespringModule.bundle.
 * Loaded on demand by SpringBoard via CCSModuleRepository hooks in components/rear/sb_rear.c so it works
 * immediately from boot_b without requiring a system27.apfs rebuild.
 *
 * Renders a classic spinning ring-of-dots monochrome template glyph (10 graduated dots). Tapping starts a
 * smooth rotation animation on the icon and exits SpringBoard after a brief delay so launchd restarts it.
 */
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <unistd.h>

@protocol CCUIContentModuleContentViewController <NSObject>
@end
@protocol CCUIContentModule <NSObject>
@end

@interface CCUIButtonModuleView : UIControl
@end

@interface CCUIButtonModuleViewController : UIViewController <CCUIContentModuleContentViewController>
@property (retain, nonatomic) UIImage *glyphImage;
@property (retain, nonatomic) UIColor *glyphColor;
@property (retain, nonatomic) UIImage *selectedGlyphImage;
@property (retain, nonatomic) UIColor *selectedGlyphColor;
@property (nonatomic, getter=isSelected) BOOL selected;
@property (readonly, nonatomic) CCUIButtonModuleView *buttonView;
- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event;
@end

static void
rs_say(NSString *line)
{
	NSData *d = [[NSString stringWithFormat:@"respring-cc: %@\n", line] dataUsingEncoding:NSUTF8StringEncoding];
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	if (fd >= 0) {
		(void)write(fd, d.bytes, d.length);
		close(fd);
	}
}

static UIImage *
respring_dots_glyph(void)
{
	/* Monochrome ring of 10 graduated dots (classic iOS respring spinner look, 28x28 pt template). */
	const CGSize sz = CGSizeMake(28.0, 28.0);
	const CGPoint center = CGPointMake(14.0, 14.0);
	const CGFloat ringR = 9.0;
	const int dotCount = 10;

	UIGraphicsBeginImageContextWithOptions(sz, NO, UIScreen.mainScreen.scale);
	CGContextRef ctx = UIGraphicsGetCurrentContext();
	if (ctx != NULL) {
		for (int i = 0; i < dotCount; i++) {
			/* Start at 12 o'clock and fade counter-clockwise so clockwise rotation reads naturally. */
			CGFloat frac = (CGFloat)i / (CGFloat)dotCount;
			CGFloat angle = (CGFloat)(-M_PI_2) - frac * (CGFloat)(2.0 * M_PI);
			CGFloat alpha = 1.0f - 0.72f * frac;
			CGFloat dotR = 2.15f - 0.75f * frac;
			CGFloat cx = center.x + ringR * cos(angle);
			CGFloat cy = center.y + ringR * sin(angle);
			[[UIColor colorWithWhite:1.0 alpha:alpha] setFill];
			CGRect dot = CGRectMake(cx - dotR, cy - dotR, dotR * 2.0, dotR * 2.0);
			CGContextFillEllipseInRect(ctx, dot);
		}
		UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
		UIGraphicsEndImageContext();
		if (img != nil) {
			return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
		}
	} else {
		UIGraphicsEndImageContext();
	}
	UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22.0
	                                                                                  weight:UIImageSymbolWeightMedium];
	UIImage *sym = [UIImage systemImageNamed:@"arrow.clockwise" withConfiguration:cfg];
	return [sym imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIView *
rs_find_glyph_view(UIView *root)
{
	if (root == nil) {
		return nil;
	}
	if ([root isKindOfClass:UIImageView.class] && ((UIImageView *)root).image != nil) {
		return root;
	}
	for (UIView *sub in root.subviews) {
		UIView *found = rs_find_glyph_view(sub);
		if (found != nil) {
			return found;
		}
	}
	return nil;
}

@interface HKRespringViewController : CCUIButtonModuleViewController
@end

@implementation HKRespringViewController {
	BOOL _respringing;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	UIImage *glyph = respring_dots_glyph();
	self.glyphImage = glyph;
	self.selectedGlyphImage = glyph;
	self.selectedGlyphColor = [UIColor systemBlueColor];
	self.selected = NO;
}

- (BOOL)shouldBeginTransitionToExpandedContentModule { return NO; }
- (BOOL)_canShowWhileLocked { return NO; }

- (void)buttonTapped:(id)sender forEvent:(UIEvent *)event
{
	(void)sender;
	(void)event;
	if (_respringing) {
		return;
	}
	_respringing = YES;
	self.selected = YES;

	UIView *spinTarget = rs_find_glyph_view(self.buttonView) ?: self.buttonView ?: self.view;
	if (spinTarget != nil) {
		CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
		spin.fromValue = @(0.0);
		spin.toValue = @(2.0 * M_PI);
		spin.duration = 0.70;
		spin.repeatCount = HUGE_VALF;
		spin.removedOnCompletion = NO;
		[spinTarget.layer addAnimation:spin forKey:@"hk_respring_spin"];
	}
	rs_say(@"respringing SpringBoard...");
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(420 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
		exit(0);
	});
}

@end

@interface HKRespringModule : NSObject <CCUIContentModule>
@end

@implementation HKRespringModule {
	HKRespringViewController *_controller;
}

- (UIViewController *)contentViewController
{
	if (_controller == nil) {
		_controller = [[HKRespringViewController alloc] initWithNibName:nil bundle:nil];
	}
	return _controller;
}

@end
