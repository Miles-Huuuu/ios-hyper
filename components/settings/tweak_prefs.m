/*
 * Tweaks' settings in Settings, built into the system (2026-11-24): libhakios-tweakprefs.dylib, put into Settings
 * (Preferences) by the kernel (etc/inject.conf).
 *
 * iOS 27's Settings root is a SwiftUI list (module SettingsApp: SettingsSidebarList / StaticSettingsSidebarListItemProvider);
 * PSUIPrefsListController / PrefsListController -- the only classes PreferenceLoader 2.2.6 hooks -- are gone, so its hook
 * never installs and no tweak's pane shows. Here a "Tweaks" row is added under the root list; it opens PreferenceLoader's
 * entries (/var/jb/Library/PreferenceLoader/Preferences/*.plist) in a real PSListController, made with libprefs' own
 * -specifiersFromEntry:sourcePreferenceLoaderBundlePath:title:, so tweak bundles load exactly as they did before.
 * Lines on /dev/console: "hakios-tweakprefs: ...".
 *
 * 11-25: the root list is found by its SwiftUI host's class name (…CollectionViewListDataSource<SettingsApp.
 * SettingsSidebarListItemIdentifier>…): SwiftUI keeps .accessibilityIdentifier("…sidebar.collectionView") on its own
 * accessibility node, the UIKit view's accessibilityIdentifier stays nil (every boot of 11-24/25 logged id '(null)' and
 * never "sidebar collection view found", so the row was never added).
 *
 * 11-25 evening:
 * - The crash on "Done" (boot-r4-freeze.log: Preferences[386] "-[_UISystemGestureGateGestureRecognizer unload]:
 *   unrecognized selector", Preferences[390]/[391] SIGSEGV in objc_msgSend; frames -[PSListController
 *   _unloadBundleControllers] <- -[PSListController dealloc] <- -[PSRootController dealloc]) was NOT the dismissal: it is
 *   every release of a list filled by libprefs. iOS 27's _SpecifiersFromPlistWithCapabilities (ARC) stores an AUTORELEASED
 *   NSMutableArray into its bundleControllers out-parameter when that is nil; libprefs (MRC) hands it &_bundleControllers,
 *   so the list's ivar keeps an unretained array that is freed at the next pool drain and messaged again in -dealloc.
 *   Fix: the list's _bundleControllers is given a retained array BEFORE libprefs runs (then SpecifiersFromPlist only adds to
 *   it), for this list, for every list a tweak fills through libprefs (wrapper on the libprefs category method) and for
 *   every list of a tweak's own class (-[PSListController init]; Shuffle calls SpecifiersFromPlist itself).
 * - The list is PUSHED onto Settings' own navigation controller (system back arrow, like every pane), not presented in a
 *   PSRootController with "Done". It and every list pushed from it use Preferences' default coordinators
 *   (PSListControllerDefaultNavigationCoordinator: plain UIKit show/push), not SettingsHostUI's, which would hand a push to
 *   SwiftUI's navigation path ("managed navigation stack") and could drop the UIKit-pushed panes from the stack.
 *   11-25 night: that push was no UIKit push. Settings' stack (SwiftUI.UIKitNavigationController) hands every foreign
 *   -pushViewController:animated: to Settings' UINavigationPresentationAdaptor (SettingsNavigationSplitViewState,
 *   Preferences 0x1000c73xx), which appends a PreferencesControllerRecipe to the navigation path of the DETAIL stack. With no
 *   sidebar row selected that stack's root is empty: SwiftUI showed [list, blank detail root, Tweaks] = the blank page on the
 *   way back. SwiftUI's own pushes go through -_swiftui_pushViewController:animated: (the same method with the adaptor
 *   switched off); the Tweaks list and everything pushed above it now use that one: [list, Tweaks, ...], no path, no
 *   selection. SwiftUI touches the stack again only when its own content changes (NavigationStackCoordinator compares
 *   structural seeds; will/didShow only act when the stack is SHORTER than its content); if it then pushes a pane of its
 *   own above Tweaks (a settings link opened meanwhile), ours are taken out first so that its count stays right.
 * - The row uses Shuffle's own "Tweaks" icon (shuffle.bundle/tweak.png), the corner radius UIKit gives its inset grouped lists
 *   (_UITableInsetGroupedStyleDefaultCornerRadius: 26 pt with Solarium on a phone) and a chevron.
 *
 * 2026-12-20: a second row in the same card, GitHub: where this port comes from. The card is as wide, its rows are as high and it
 * is as far from the list as Apple's: that is read from the list's layout now. Before, a rounded view was looked for to copy,
 * none was ever found on iOS 27, and fixed numbers were used (16 pt from the sides, 24 pt apart): a little too wide and too far.
 */
#import "ir_remote_vc.h"
#import "diag_vc.h"
#import "recordings_vc.h"
#import "freeform_vc.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <notify.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

extern char **environ;

extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *sp);

#define PL_DIR   @"/var/jb/Library/PreferenceLoader/Preferences"
#define LIBPREFS "/var/jb/usr/lib/libprefs.dylib"
#define SHUFFLE_BUNDLE @"/var/jb/Library/PreferenceBundles/shuffle.bundle"   // its "tweak" image = Shuffle's Tweaks icon
#define ICON_FILE @"/hakios/share/tweaks-icon/tweak@3x.png"   // the same picture built in (root26-darwin.sh, 11-26): without Shuffle too
#define SIDEBAR  @"com.apple.settings.sidebar.collectionView"   // string in Preferences.app (SettingsApp)
#define SIDEBAR_HOST "SettingsSidebarListItemIdentifier"           // in the class name of the list's SwiftUI host view
#define CARD_TAG 0x7EA5                                          // holds both rows
#define CHEVRON_TAG 0x7EA6
#define PORT_ICON @"/hakios/share/port-icon/github@3x.png"       // (darwin/userland/port-icon)
#define HYPEROS_ICON  @"/hakios/share/port-icon/hyperos@3x.png"   // the row that restarts into HyperOS (a symbol without it)
#define PORT_URL  @"https://github.com/melvincarroz"
// a row of Apple's, measured in a screenshot of iOS 27.0's Settings (points)
#define ICON_X 18
#define TITLE_X 60                                               // the line between two rows starts here too
#define LINE_END 20                                              // from the right
#define CHEVRON_END 30                                           // its picture's left side, from the right
#define INSET_TRIES 6                                            // contentInset given up after this many SwiftUI resets
#define ICON_PT 28                                               // Settings asks IconServices for 28x28 pt icons (log)
#define SUI_NAV  "_TtC7SwiftUI25UIKitNavigationController"        // Settings' stack; its push hands over to Settings' adaptor
#define ROW_RADIUS 26                                            // _UITableInsetGroupedStyleDefaultCornerRadius, Solarium

static void say(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void
say(NSString *fmt, ...)
{
	static int said;
	if (said++ > 160) {
		return;
	}
	va_list ap;
	va_start(ap, fmt);
	NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	NSString *line = [NSString stringWithFormat:@"hakios-tweakprefs: %@\n", s];
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	if (fd >= 0) {
		const char *c = line.UTF8String;
		write(fd, c, strlen(c));
		close(fd);
	}
}

static BOOL
replace(Class cls, SEL sel, IMP mine, IMP *orig)
{
	Method m = cls != Nil ? class_getInstanceMethod(cls, sel) : NULL;
	if (m == NULL) {
		return NO;
	}
	*orig = method_getImplementation(m);
	if (!class_addMethod(cls, sel, mine, method_getTypeEncoding(m))) {
		method_setImplementation(class_getInstanceMethod(cls, sel), mine);
	}
	return YES;
}

static void
set_ivar(id obj, Class owner, const char *name, id value)       // a strong ivar of PSListController / PSViewController (ARC)
{
	Ivar iv = owner != Nil ? class_getInstanceVariable(owner, name) : NULL;
	if (iv != NULL && obj != nil) {
		object_setIvarWithStrongDefault(obj, iv, value);
	}
}

// ---------- libprefs on iOS 27: the list keeps its bundle controllers ----------

// a retained (empty) array in _bundleControllers before SpecifiersFromPlist sees &_bundleControllers: it then only adds to it
static void
keep_bundle_controllers(id list)
{
	Ivar iv = class_getInstanceVariable(objc_getClass("PSListController"), "_bundleControllers");
	if (iv == NULL || list == nil) {
		return;
	}
	__unsafe_unretained id have = object_getIvar(list, iv);
	if (have == nil) {
		object_setIvarWithStrongDefault(list, iv, [NSMutableArray array]);
	}
}

static IMP orig_from_entry;
static id
my_from_entry(id self, SEL _cmd, id entry, id path, id title)
{
	keep_bundle_controllers(self);
	return ((id (*)(id, SEL, id, id, id))orig_from_entry)(self, _cmd, entry, path, title);
}

// tweaks that call SpecifiersFromPlist themselves with &_bundleControllers (Shuffle's shuffle.dylib dlsyms
// "SpecifiersFromPlist" and names "_bundleControllers") get the same: every list whose class is not Apple's (not in
// /System, /usr/lib or /Applications, or made at run time like ours) starts with a retained array. -[PSListController init] is the
// designated one on 27 (-initForContentSize: only calls it).
typedef id __attribute__((ns_returns_retained)) (*init_imp_t)(id __attribute__((ns_consumed)), SEL);
static init_imp_t orig_list_init;
static id __attribute__((ns_returns_retained))
my_list_init(id __attribute__((ns_consumed)) self, SEL _cmd)
{
	id me = orig_list_init(self, _cmd);
	const char *img = me != nil ? class_getImageName(object_getClass(me)) : NULL;
	if (me != nil && (img == NULL || (strncmp(img, "/System/", 8) != 0 && strncmp(img, "/usr/lib/", 9) != 0 &&
	    strncmp(img, "/Applications/", 14) != 0))) {
		keep_bundle_controllers(me);
	}
	return me;
}

// once libprefs is loaded (PreferenceLoader loads it; tweak_specifiers dlopens it): every list a tweak fills through it is safe
static void
wrap_libprefs(void)
{
	static BOOL done;
	SEL sel = sel_registerName("specifiersFromEntry:sourcePreferenceLoaderBundlePath:title:");
	Class ps = objc_getClass("PSListController");
	if (done || ps == Nil || class_getInstanceMethod(ps, sel) == NULL) {
		return;
	}
	done = replace(ps, sel, (IMP)my_from_entry, &orig_from_entry);
	say(@"libprefs: %s (its lists keep a retained bundle-controller array; iOS 27 hands back an autoreleased one)",
	    done ? "wrapped" : "NOT wrapped");
}

// ---------- the list: HKTweaksListController : PSListController (made at run time, no Preferences headers) ----------

static NSArray *
tweak_specifiers(id list)
{
	if (dlopen(LIBPREFS, RTLD_NOW) == NULL) {               // normally already loaded by PreferenceLoader.dylib
		say(@"libprefs: %s", dlerror());
	}
	wrap_libprefs();
	SEL fromEntry = sel_registerName("specifiersFromEntry:sourcePreferenceLoaderBundlePath:title:");
	SEL passes = sel_registerName("environmentPassesPreferenceLoaderFilter:");
	Class spec = objc_getClass("PSSpecifier");
	NSMutableArray *out = [NSMutableArray array];
	NSArray *items = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:PL_DIR error:NULL]
	    sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

	keep_bundle_controllers(list);                           // also if the wrapper could not be put in
	for (NSString *item in items) {
		if (![item.pathExtension isEqualToString:@"plist"]) {
			continue;
		}
		NSString *full = [PL_DIR stringByAppendingPathComponent:item];
		NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:full];
		NSDictionary *entry = pl[@"entry"];
		if (![entry isKindOfClass:[NSDictionary class]]) {
			continue;
		}
		id filter = pl[@"filter"] ?: pl[@"pl_filter"];
		if (filter != nil && [spec respondsToSelector:passes] &&
		    !((BOOL (*)(id, SEL, id))objc_msgSend)(spec, passes, filter)) {
			continue;
		}
		if (![list respondsToSelector:fromEntry]) {
			say(@"libprefs category missing -- %@ skipped", item);
			continue;
		}
		NSArray *s = ((id (*)(id, SEL, id, id, id))objc_msgSend)(list, fromEntry, entry,
		    [full stringByDeletingLastPathComponent], [item stringByDeletingPathExtension]);
		say(@"%@: %lu specifier(s)", item, (unsigned long)s.count);
		if (s.count > 0) {
			[out addObjectsFromArray:s];
		}
	}
	return out;
}

static id
hk_specifiers(id self, SEL _cmd)
{
	Ivar iv = class_getInstanceVariable(objc_getClass("PSListController"), "_specifiers");
	id have = iv != NULL ? object_getIvar(self, iv) : nil;
	if (have == nil) {
		NSMutableArray *all = [tweak_specifiers(self) mutableCopy];
		if (all.count == 0) {
			id empty = ((id (*)(id, SEL, id))objc_msgSend)(objc_getClass("PSSpecifier"),
			    sel_registerName("groupSpecifierWithName:"), @"No tweak settings installed");
			[all addObject:empty];
		}
		have = all;
		if (iv != NULL) {
			object_setIvarWithStrongDefault(self, iv, have);   // retains, also if the layout is unknown
		}
	}
	return have;
}

// -dealloc: the line after super's -dealloc (which runs -_unloadBundleControllers) = it went through
static void
hk_dealloc(__unsafe_unretained id self, SEL _cmd)
{
	Ivar iv = class_getInstanceVariable(objc_getClass("PSListController"), "_bundleControllers");
	__unsafe_unretained NSArray *bc = iv != NULL ? object_getIvar(self, iv) : nil;
	unsigned long n = (unsigned long)bc.count;
	((void (*)(id, SEL))class_getMethodImplementation(objc_getClass("PSListController"), _cmd))(self, _cmd);
	say(@"Tweaks list released (%lu bundle controller(s) unloaded): no crash", n);
}

// ---------- pushes from the list and below it: Preferences' default (UIKit) coordinators ----------

static Class hk_coordinator_class(void);

// a list pushed from the Tweaks list (a tweak's pane) gets the same coordinators, so its own pushes stay plain UIKit too
static void
use_default_coordinators(id list)
{
	Class ps = objc_getClass("PSListController");
	Class pv = objc_getClass("PSViewController");
	Class nc = hk_coordinator_class();
	Class vc = objc_getClass("PSViewControllerDefaultNavigationCoordinator");
	Class ac = objc_getClass("PSListControllerDefaultSpecifierActionCoordinator");
	// PSViewController keeps a coordinator of its own (same ivar name; a pane that is no list pushes through it):
	// SettingsHostUI's asks the navigation controller for Settings' proxy and appends to the path
	if (pv != Nil && vc != Nil && [list isKindOfClass:pv]) {
		set_ivar(list, pv, "_navigationCoordinator", [[vc alloc] init]);
	}
	if (ps == Nil || ![list isKindOfClass:ps]) {
		return;
	}
	if (nc != Nil) {
		set_ivar(list, ps, "_navigationCoordinator", [[nc alloc] init]);
	}
	if (ac != Nil) {
		set_ivar(list, ps, "_specifierActionCoordinator", [[ac alloc] init]);
	}
}

static IMP default_push;
static void
hk_push(id self, SEL _cmd, id list, id vc, id root, id applicator, BOOL animated)
{
	use_default_coordinators(vc);
	say(@"push from %@: %@", NSStringFromClass([list class]), NSStringFromClass([vc class]));
	((void (*)(id, SEL, id, id, id, id, BOOL))default_push)(self, _cmd, list, vc, root, applicator, animated);
}

// HKTweaksNavigationCoordinator : PSListControllerDefaultNavigationCoordinator (Preferences.framework, iOS 27): its push =
// the default one (showViewController:sender: on the list, i.e. a push on the list's navigation controller)
static Class
hk_coordinator_class(void)
{
	static Class cls;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		Class base = objc_getClass("PSListControllerDefaultNavigationCoordinator");
		SEL sel = sel_registerName("listController:pushViewController:givenRootController:"
		    "withModalStylePopupStateApplicator:animated:");
		Method m = base != Nil ? class_getInstanceMethod(base, sel) : NULL;
		if (m == NULL) {
			say(@"PSListControllerDefaultNavigationCoordinator missing: Settings' own coordinator is kept");
			return;
		}
		default_push = method_getImplementation(m);
		cls = objc_allocateClassPair(base, "HKTweaksNavigationCoordinator", 0);
		class_addMethod(cls, sel, (IMP)hk_push, method_getTypeEncoding(m));
		objc_registerClassPair(cls);
	});
	return cls;
}

static Class
tweaks_class(void)
{
	static Class cls;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		Class base = objc_getClass("PSListController");
		if (base == Nil) {
			return;
		}
		cls = objc_allocateClassPair(base, "HKTweaksListController", 0);
		Method m = class_getInstanceMethod(base, sel_registerName("specifiers"));
		class_addMethod(cls, sel_registerName("specifiers"), (IMP)hk_specifiers, method_getTypeEncoding(m));
		Method d = class_getInstanceMethod([NSObject class], sel_registerName("dealloc"));
		class_addMethod(cls, sel_registerName("dealloc"), (IMP)hk_dealloc, method_getTypeEncoding(d));
		objc_registerClassPair(cls);
	});
	return cls;
}

// ---------- Settings' stack: pushes of and above the Tweaks list bypass Settings' adaptor ----------

typedef void (*push_imp_t)(id, SEL, id, BOOL);
typedef id (*pop_imp_t)(id, SEL, BOOL);
static IMP orig_push, orig_sui_push, orig_pop;                   // -[UIKitNavigationController push… / _swiftui_push… / pop…]
static int direct_push;                                          // > 0: one of ours is on its way (main thread)
static int direct_pop;                                           // > 0: one of ours is popping (main thread)

static BOOL
is_our_vc(UIViewController *vc)
{
	if (vc == nil) return NO;
	Class lc = tweaks_class();
	if (lc != Nil && [vc isKindOfClass:lc]) return YES;
	NSString *cn = NSStringFromClass([vc class]);
	return [cn isEqualToString:@"HKXiaomiController"] ||
	       [cn isEqualToString:@"HKRearController"] ||
	       [cn isEqualToString:@"HKFreeformPrefsController"] ||
	       [cn isEqualToString:@"HKFreeformAppsController"] ||
	       [cn isEqualToString:@"HKIRRemoteController"] ||
	       [cn isEqualToString:@"HKDiagController"] ||
	       [cn isEqualToString:@"HKJITController"];
}

static NSString *
stack_text(UINavigationController *nav)
{
	NSMutableArray *a = [NSMutableArray array];
	for (UIViewController *v in nav.viewControllers) {
		NSString *n = NSStringFromClass([v class]);
		[a addObject:n.length > 44 ? [n substringToIndex:44] : n];
	}
	return [NSString stringWithFormat:@"[%@]", [a componentsJoinedByString:@" | "]];
}

// index of the Tweaks list (or Xiaomi root) in a stack, or NSNotFound
static NSUInteger
our_index(UINavigationController *nav)
{
	NSArray *vcs = nav.viewControllers;
	for (NSUInteger i = 0; i < vcs.count; i++) {
		if (is_our_vc(vcs[i])) {
			return i;
		}
	}
	return NSNotFound;
}

// a real UIKit push: SwiftUI's own way if it is there, else UINavigationController's method without SwiftUI's override
static void
push_direct(UINavigationController *nav, UIViewController *vc, BOOL animated)
{
	SEL sui = sel_registerName("_swiftui_pushViewController:animated:");
	Class sn = objc_getClass(SUI_NAV);
	if (sn == Nil || ![nav isKindOfClass:sn]) {
		[nav pushViewController:vc animated:animated];           // a plain UIKit stack: nothing in between
		return;
	}
	direct_push++;
	if ([nav respondsToSelector:sui]) {
		((push_imp_t)objc_msgSend)(nav, sui, vc, animated);
	} else {
		SEL p = @selector(pushViewController:animated:);
		((push_imp_t)class_getMethodImplementation([UINavigationController class], p))(nav, p, vc, animated);
	}
	direct_push--;
}

// any push (a tweak's pane, -showViewController:sender:, a tweak's own code) while the Tweaks list is in the stack
static void
my_push(UINavigationController *self, SEL _cmd, UIViewController *vc, BOOL animated)
{
	if (direct_push > 0 || vc == nil || our_index(self) == NSNotFound) {
		((push_imp_t)orig_push)(self, _cmd, vc, animated);
		return;
	}
	use_default_coordinators(vc);
	push_direct(self, vc, animated);
	say(@"pushed above Tweaks: %@", stack_text(self));
}

// SwiftUI pushes a pane of its own while ours are in the stack: ours go first
static void
my_sui_push(UINavigationController *self, SEL _cmd, UIViewController *vc, BOOL animated)
{
	SEL set = sel_registerName("_swiftui_setViewControllers:animated:");
	NSUInteger at = direct_push > 0 || vc == nil ? NSNotFound : our_index(self);
	if (at == NSNotFound || at == 0 || ![self respondsToSelector:set]) {
		((push_imp_t)orig_sui_push)(self, _cmd, vc, animated);
		return;
	}
	NSArray *all = [[self.viewControllers subarrayWithRange:NSMakeRange(0, at)] arrayByAddingObject:vc];
	say(@"Settings pushes %@: the Tweaks panes are taken out of the stack", NSStringFromClass([vc class]));
	((push_imp_t)objc_msgSend)(self, set, all, animated);
}

static UIViewController *
my_pop(UINavigationController *self, SEL _cmd, BOOL animated)
{
	UIViewController *top = self.topViewController;
	if (direct_pop > 0 || top == nil || !is_our_vc(top)) {
		return ((pop_imp_t)orig_pop)(self, _cmd, animated);
	}
	/* r106: keep SwiftUI's UIKitNavigationController synced when popping a UIKit-only Xiaomi/Freeform page
	 * (prevents white screen on right-swipe back via RedwoodEdgeBackApp). */
	SEL suiPop = sel_registerName("_swiftui_popViewControllerAnimated:");
	if ([self respondsToSelector:suiPop]) {
		direct_pop++;
		UIViewController *r = ((pop_imp_t)objc_msgSend)(self, suiPop, animated);
		direct_pop--;
		say(@"popped ours via _swiftui_pop (%@) -> %@", NSStringFromClass([top class]), stack_text(self));
		return r;
	}
	direct_pop++;
	UIViewController *r = ((pop_imp_t)orig_pop)(self, _cmd, animated);
	direct_pop--;
	return r;
}

static BOOL
hook_stack(void)
{
	static BOOL done;
	Class sn = objc_getClass(SUI_NAV);
	if (!done && sn != Nil) {
		done = replace(sn, @selector(pushViewController:animated:), (IMP)my_push, &orig_push);
		replace(sn, sel_registerName("_swiftui_pushViewController:animated:"), (IMP)my_sui_push, &orig_sui_push);
		replace(sn, @selector(popViewControllerAnimated:), (IMP)my_pop, &orig_pop);
	}
	return done;
}

// ---------- the entry point: a "Tweaks" row under the SwiftUI root list ----------

static UIViewController *
owner_of(UIView *v)
{
	for (UIResponder *r = v; r != nil; r = r.nextResponder) {
		if ([r isKindOfClass:[UIViewController class]]) {
			return (UIViewController *)r;
		}
	}
	return nil;
}

static __weak UINavigationController *modal_nav;                 // only if no navigation controller was found

#define REAR_TIMEOUT_FILE @"/var/mobile/Library/Preferences/com.ioshyper.rear.timeout"
#define REAR_NET_LYRICS_FILE @"/var/mobile/Library/Preferences/com.ioshyper.rear.net-lyrics"
#define REAR_GATE_FILE @"/var/mobile/Library/Preferences/com.ioshyper.rear.face-gate"
#define REAR_TIMEOUT_DEFAULT 180
#define REAR_TIMEOUT_GATED 10

static int
rear_sysctl_get(const char *name, int fallback)
{
	int v = fallback;
	size_t n = sizeof(v);
	return sysctlbyname(name, &v, &n, NULL, 0) == 0 ? v : fallback;
}

static void
rear_sysctl_set(const char *name, int v)
{
	(void)sysctlbyname(name, NULL, NULL, &v, sizeof(v));
}

static int
rear_read_timeout(void)
{
	NSString *txt = [NSString stringWithContentsOfFile:REAR_TIMEOUT_FILE encoding:NSUTF8StringEncoding error:nil];
	if (txt.length > 0) {
		int v = txt.intValue;
		return (v <= 0) ? 0 : (v < 5 ? 5 : (v > 3600 ? 3600 : v));
	}
	return rear_sysctl_get("kern.hakios.rear_face_gate", 0) != 0 ? REAR_TIMEOUT_GATED : REAR_TIMEOUT_DEFAULT;       /* reard's own */
}

static void
rear_save_timeout(int secs)
{
	int v = (secs <= 0) ? 0 : (secs < 5 ? 5 : (secs > 3600 ? 3600 : secs));
	NSString *dir = [REAR_TIMEOUT_FILE stringByDeletingLastPathComponent];
	[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
	NSString *out = [NSString stringWithFormat:@"%d\n", v];
	[out writeToFile:REAR_TIMEOUT_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
	rear_sysctl_set("kern.hakios.rear_face_timeout", v);
	say(@"rear settings: timeout saved = %ds", v);
}

static BOOL
rear_read_net_lyrics_enabled(void)
{
	return [[NSFileManager defaultManager] fileExistsAtPath:REAR_NET_LYRICS_FILE];
}

static void
rear_save_net_lyrics_enabled(BOOL enabled)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	if (enabled) {
		NSString *dir = [REAR_NET_LYRICS_FILE stringByDeletingLastPathComponent];
		[fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
		[@"1\n" writeToFile:REAR_NET_LYRICS_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
	} else {
		[fm removeItemAtPath:REAR_NET_LYRICS_FILE error:nil];
	}
	say(@"rear settings: net lyrics = %@", enabled ? @"on" : @"off");
}

@interface HKTweaksTarget : NSObject
+ (void)open:(UIControl *)sender;
+ (void)openPort:(UIControl *)sender;
+ (void)switchToHyperOS:(UIView *)sender;
+ (void)openXiaomi:(UIControl *)sender;
+ (void)present:(UIViewController *)list over:(UIViewController *)host sender:(UIView *)sender;
+ (void)close:(id)sender;
@end

// Edge Back (components/edgeback): SpringBoard reads this, and tells the kernel and, through it, the apps opened after
#define EDGE_DOMAIN CFSTR("com.redwood.edgeback")

static BOOL
edge_back_on(void)
{
	CFPreferencesSynchronize(EDGE_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	id v = CFBridgingRelease(CFPreferencesCopyValue(CFSTR("enabled"), EDGE_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
	return [v respondsToSelector:@selector(boolValue)] && [v boolValue];
}

static void
edge_back_set(BOOL on)
{
	CFPreferencesSetValue(CFSTR("enabled"), on ? kCFBooleanTrue : kCFBooleanFalse, EDGE_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	CFPreferencesSynchronize(EDGE_DOMAIN, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
	notify_post("com.redwood.edgeback/reload");
	say(@"xiaomi: edge back %@", on ? @"on" : @"off");
}

// Quick ball and Side toolbox (components/edgeback/edge_tools.m)
#define EDGE_TOOLS_FILE @"/var/mobile/Library/Preferences/com.redwood.edgetools.plist"

static BOOL
edge_tool_on(NSString *key)
{
	NSNumber *v = [NSDictionary dictionaryWithContentsOfFile:EDGE_TOOLS_FILE][key];
	if (![v isKindOfClass:[NSNumber class]]) {
		return [key isEqualToString:@"volDownPowerShot"];
	}
	return v.boolValue;
}

static void
edge_tool_set(NSString *key, BOOL on)
{
	NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:EDGE_TOOLS_FILE] ?: [NSMutableDictionary dictionary];
	d[key] = @(on);
	BOOL ok = [d writeToFile:EDGE_TOOLS_FILE atomically:YES];
	notify_post("com.redwood.edgetools/reload");
	say(@"xiaomi: %@ %@%@", key, on ? @"on" : @"off", ok ? @"" : @" (NOT SAVED)");
}

static BOOL
chinese(void)
{
	return [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
}

static NSString *
xiaomi_title(void)
{
	return chinese() ? @"小米" : @"Xiaomi";
}

// Settings > Xiaomi: what the phone's own system and hardware have beyond an iPhone. A part the kernel does not have is not shown.
// ---------- Xiaomi > Rear Display: the pages of HyperOS's own settings, as iOS's ----------

#define REAR_OPTIONS_FILE @"/var/mobile/Library/Preferences/com.ioshyper.rear.options.plist"   // reard and SpringBoard read it
#define REAR_PREFS_FILE   @"/var/mobile/Library/Preferences/com.ioshyper.rear.plist"           // Control Center's button writes it too
#define REAR_ICON_PT 29

static BOOL
rear_option(NSString *key, BOOL otherwise)
{
	NSNumber *v = [NSDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE][key];
	return [v isKindOfClass:[NSNumber class]] ? v.boolValue : otherwise;
}

static void
rear_option_set(NSString *key, BOOL on)
{
	NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE] ?: [NSMutableDictionary dictionary];
	d[key] = @(on);
	[d writeToFile:REAR_OPTIONS_FILE atomically:YES];
	notify_post("com.ioshyper.rear.options.changed");
	say(@"rear settings: %@ = %d", key, on);
}

static int
rear_option_int(NSString *key, int otherwise)
{
	NSNumber *v = [NSDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE][key];
	return [v isKindOfClass:[NSNumber class]] ? v.intValue : otherwise;
}

static NSString *
rear_option_str(NSString *key, NSString *otherwise)
{
	id v = [NSDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE][key];
	return [v isKindOfClass:[NSString class]] && ((NSString *)v).length > 0 ? v : otherwise;
}

static void
rear_option_set_str(NSString *key, NSString *val)
{
	NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE] ?: [NSMutableDictionary dictionary];
	d[key] = val ?: @"auto";
	[d writeToFile:REAR_OPTIONS_FILE atomically:YES];
	say(@"rear settings: %@ = %@", key, val);
}

static void
rear_option_set_val(NSString *key, id val)
{
	if (val == nil) { return; }
	NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:REAR_OPTIONS_FILE] ?: [NSMutableDictionary dictionary];
	d[key] = val;
	[d writeToFile:REAR_OPTIONS_FILE atomically:YES];
	notify_post("com.ioshyper.rear.options.changed");
	say(@"rear settings: %@ = %@", key, val);
}

typedef NS_ENUM(NSInteger, HKRearPage) {
	HKRearMain, HKRearManage, HKRearNotes, HKRearAlwaysOn, HKRearShot, HKRearAbout, HKRearCamera, HKAccess, HKRearFrontAod, HKRearBrightness /* (an icon only) */
};

// the pictures of the rows, drawn: sizes are parts of the icon's side
static UIImage *
rear_icon(HKRearPage page)
{
	const CGFloat z = REAR_ICON_PT;
	return [[[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(z, z)] imageWithActions:^(UIGraphicsImageRendererContext *c) {
		(void)c;
		UIColor *blue = [UIColor colorWithRed:0.23 green:0.51 blue:0.965 alpha:1], *purple = [UIColor colorWithRed:0.463 green:0.408 blue:0.933 alpha:1];
		UIColor *red = [UIColor colorWithRed:0.902 green:0.29 blue:0.235 alpha:1], *yellow = [UIColor colorWithRed:0.957 green:0.741 blue:0.27 alpha:1];
		UIColor *under = page == HKRearMain || page == HKRearShot || page == HKRearCamera ? purple : page == HKRearNotes ? red :
		    page == HKRearAlwaysOn ? UIColor.blackColor : page == HKRearBrightness ? yellow :
		    page == HKAccess ? [UIColor colorWithRed:0.19 green:0.50 blue:1 alpha:1] : blue;
		UIBezierPath *(^box)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat r) {
			return [UIBezierPath bezierPathWithRoundedRect:CGRectMake(x * z, y * z, w * z, h * z) cornerRadius:r * z];
		};
		UIBezierPath *(^dot)(CGFloat, CGFloat, CGFloat) = ^(CGFloat x, CGFloat y, CGFloat r) {
			return [UIBezierPath bezierPathWithOvalInRect:CGRectMake((x - r) * z, (y - r) * z, 2 * r * z, 2 * r * z)];
		};
		UIBezierPath *(^lines)(const CGFloat *, int, BOOL) = ^(const CGFloat *p, int n, BOOL closed) {
			UIBezierPath *b = [UIBezierPath bezierPath];
			[b moveToPoint:CGPointMake(p[0] * z, p[1] * z)];
			for (int i = 1; i < n; i++) {
				[b addLineToPoint:CGPointMake(p[2 * i] * z, p[2 * i + 1] * z)];
			}
			if (closed) {
				[b closePath];
			}
			b.lineJoinStyle = kCGLineJoinRound;
			b.lineCapStyle = kCGLineCapRound;
			b.lineWidth = 0.05 * z;
			return b;
		};
		void (^symbol)(NSString *, CGFloat, CGFloat, CGFloat, CGFloat) = ^(NSString *name, CGFloat side, CGFloat x, CGFloat y, CGFloat turn) {
			UIImage *s = [[UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:side * z weight:UIImageSymbolWeightMedium]]
			    imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
			CGContextRef g = c.CGContext;
			CGContextSaveGState(g);
			CGContextTranslateCTM(g, x * z, y * z);
			CGContextRotateCTM(g, turn);
			[s drawInRect:CGRectMake(-s.size.width / 2, -s.size.height / 2, s.size.width, s.size.height)];
			CGContextRestoreGState(g);
		};
		[under setFill];
		[box(0, 0, 1, 1, 0.235) fill];
		[UIColor.whiteColor set];
		switch (page) {
		case HKRearMain:
			[box(0.167, 0.248, 0.669, 0.501, 0.1) fill];
			[under setFill];
			[dot(0.304, 0.391, 0.096) fill];
			[dot(0.304, 0.606, 0.096) fill];
			break;
		case HKRearManage: {
			static const CGFloat top[] = { 0.5, 0.222, 0.793, 0.396, 0.5, 0.57, 0.207, 0.396 };
			static const CGFloat low[] = { 0.29, 0.54, 0.5, 0.662, 0.71, 0.54, 0.793, 0.594, 0.5, 0.765, 0.207, 0.594 };
			UIBezierPath *a = lines(top, 4, YES), *b = lines(low, 6, YES);
			[a fill], [a stroke], [b fill];
			b.lineWidth = 0.03 * z;
			[b stroke];
			break;
		}
		case HKRearNotes:
			[box(0.223, 0.213, 0.559, 0.564, 0.085) fill];
			[under setFill];
			[dot(0.708, 0.287, 0.134) fill];
			[UIColor.whiteColor setFill];
			[dot(0.708, 0.287, 0.084) fill];
			break;
		case HKRearAlwaysOn:
			[box(0.262, 0.188, 0.471, 0.619, 0.075) fill];
			[under setFill];
			[box(0.322, 0.248, 0.356, 0.178, 0.045) fill];
			break;
		case HKAccess:
			{
				static const CGFloat arms[] = { 0.24, 0.366, 0.42, 0.398, 0.58, 0.398, 0.76, 0.366 };
				UIBezierPath *a = lines(arms, 4, NO);
				a.lineWidth = 0.08 * z;
				[a stroke];
				[dot(0.5, 0.245, 0.1) fill];
				[box(0.388, 0.362, 0.224, 0.27, 0.04) fill];
				[box(0.388, 0.5, 0.09, 0.31, 0.035) fill];
				[box(0.522, 0.5, 0.09, 0.31, 0.035) fill];
			}
			break;
		case HKRearShot: {
			static const CGFloat frame[] = { 0.262, 0.47, 0.262, 0.235, 0.743, 0.235, 0.743, 0.47 };
			[lines(frame, 4, NO) stroke];
			symbol(@"scissors", 0.47, 0.5, 0.56, -M_PI_2);
			break;
		}
		case HKRearAbout:
			symbol(@"hand.point.up.left.fill", 0.58, 0.5, 0.5, 0);
			break;
		case HKRearCamera: {
			[box(0.205, 0.29, 0.59, 0.475, 0.09) fill];
			[box(0.36, 0.215, 0.28, 0.2, 0.07) fill];
			[under setStroke];
			UIBezierPath *ring = dot(0.5, 0.525, 0.125);
			ring.lineWidth = 0.055 * z;
			[ring stroke];
			break;
		}
		case HKRearBrightness:
			symbol(@"sun.max.fill", 0.62, 0.5, 0.5, 0);
			break;
		case HKRearFrontAod:
			symbol(@"moon.stars.fill", 0.56, 0.5, 0.5, 0);
			break;
		}
	}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static NSString *
rear_title(HKRearPage page)
{
	BOOL zh = chinese();
	switch (page) {
	case HKRearMain: return zh ? @"背屏" : @"Rear display";
	case HKRearManage: return zh ? @"背屏管理" : @"Manage rear display";
	case HKRearNotes: return zh ? @"通知" : @"Notifications";
	case HKRearAlwaysOn: return zh ? @"息屏显示" : @"Always-on display";
	case HKRearShot: return zh ? @"截屏" : @"Screenshot";
	case HKRearAbout: return zh ? @"关于背屏" : @"About rear display";
	case HKRearCamera: return zh ? @"相机" : @"Camera";
	case HKAccess: return zh ? @"辅助功能" : @"Accessibility";
	case HKRearFrontAod: return zh ? @"息屏显示" : @"Always-On Display";
	case HKRearBrightness: return zh ? @"亮度" : @"Brightness";
	}
	return @"";
}

// two pages are called otherwise than their rows
static NSString *
rear_page_title(HKRearPage page)
{
	BOOL zh = chinese();
	return page == HKRearNotes ? (zh ? @"背屏通知" : @"Rear display notifications") :
	    page == HKRearShot ? (zh ? @"背屏截屏" : @"Rear display screenshot") : rear_title(page);
}

// ---- the drawings, measured in HyperOS's own pages; every number is a part of the picture's side ----

static UIColor *
line_color(BOOL faint)
{
	return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
		BOOL dark = t.userInterfaceStyle == UIUserInterfaceStyleDark;
		return faint ? (dark ? [UIColor colorWithRed:0.25 green:0.26 blue:0.31 alpha:1] : [UIColor colorWithRed:0.867 green:0.878 blue:0.914 alpha:1])
		             : (dark ? [UIColor colorWithRed:0.45 green:0.47 blue:0.56 alpha:1] : [UIColor colorWithRed:0.745 green:0.769 blue:0.847 alpha:1]);
	}];
}

typedef NS_ENUM(NSInteger, HKDrawing) { HKDrawHalf, HKDrawWhole, HKDrawNote, HKDrawPages, HKDrawFrontAod };

@interface HKBackView : UIView
@property (nonatomic) HKDrawing drawing;
@end

@implementation HKBackView
- (instancetype)initWithDrawing:(HKDrawing)drawing
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		_drawing = drawing;
		self.opaque = NO;
		self.backgroundColor = UIColor.clearColor;
		self.userInteractionEnabled = NO;
		self.contentMode = UIViewContentModeRedraw;
	}
	return self;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
	[super traitCollectionDidChange:previous];
	[self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect
{
	(void)rect;
	CGFloat z = MIN(self.bounds.size.width, self.bounds.size.height);
	UIColor *line = line_color(NO), *faint = line_color(YES);
	UIBezierPath *(^box)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat r) {
		return [UIBezierPath bezierPathWithRoundedRect:CGRectMake(x0 * z, y0 * z, (x1 - x0) * z, (y1 - y0) * z) cornerRadius:r * z];
	};
	UIBezierPath *(^dot)(CGFloat, CGFloat, CGFloat) = ^(CGFloat x, CGFloat y, CGFloat r) {
		return [UIBezierPath bezierPathWithOvalInRect:CGRectMake((x - r) * z, (y - r) * z, 2 * r * z, 2 * r * z)];
	};
	// the body's line, open at the bottom unless it is the whole phone
	void (^body)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, BOOL) = ^(CGFloat x0, CGFloat y0, CGFloat x1, CGFloat y1, CGFloat w, CGFloat r, BOOL whole) {
		CGFloat h = w / 2;
		CGContextRef g = UIGraphicsGetCurrentContext();
		CGContextSaveGState(g);
		UIRectClip(CGRectMake(0, 0, z, y1 * z));
		UIBezierPath *b = box(x0 + h, y0 + h, x1 - h, whole ? y1 - h : y1 + 0.5, r - h);
		b.lineWidth = w * z;
		[line setStroke];
		[b stroke];
		CGContextRestoreGState(g);
	};
	if (_drawing == HKDrawHalf || _drawing == HKDrawWhole) {
		NSString *cid = rear_option_str(@"screenshotColor", @"auto");
		UIColor *hi, *mid, *lo, *rim;
		BOOL isLight = [cid isEqualToString:@"white"];
		if (isLight) {
			hi = [UIColor colorWithRed:0.96 green:0.96 blue:0.97 alpha:1];
			mid = [UIColor colorWithRed:0.86 green:0.87 blue:0.89 alpha:1];
			lo = [UIColor colorWithRed:0.75 green:0.77 blue:0.80 alpha:1];
			rim = [UIColor colorWithRed:0.99 green:0.99 blue:1.0 alpha:0.9];
		} else if ([cid isEqualToString:@"purple"]) {
			hi = [UIColor colorWithRed:0.62 green:0.60 blue:0.69 alpha:1];
			mid = [UIColor colorWithRed:0.48 green:0.46 blue:0.55 alpha:1];
			lo = [UIColor colorWithRed:0.34 green:0.32 blue:0.40 alpha:1];
			rim = [UIColor colorWithRed:0.76 green:0.74 blue:0.83 alpha:0.75];
		} else if ([cid isEqualToString:@"green"]) {
			hi = [UIColor colorWithRed:0.46 green:0.55 blue:0.49 alpha:1];
			mid = [UIColor colorWithRed:0.33 green:0.41 blue:0.35 alpha:1];
			lo = [UIColor colorWithRed:0.22 green:0.28 blue:0.24 alpha:1];
			rim = [UIColor colorWithRed:0.60 green:0.69 blue:0.62 alpha:0.75];
		} else if ([cid isEqualToString:@"orange"]) {
			hi = [UIColor colorWithRed:0.88 green:0.64 blue:0.43 alpha:1];
			mid = [UIColor colorWithRed:0.75 green:0.51 blue:0.31 alpha:1];
			lo = [UIColor colorWithRed:0.56 green:0.36 blue:0.21 alpha:1];
			rim = [UIColor colorWithRed:0.95 green:0.76 blue:0.58 alpha:0.80];
		} else {
			hi = [UIColor colorWithRed:0.28 green:0.29 blue:0.31 alpha:1];
			mid = [UIColor colorWithRed:0.18 green:0.19 blue:0.21 alpha:1];
			lo = [UIColor colorWithRed:0.10 green:0.11 blue:0.12 alpha:1];
			rim = [UIColor colorWithRed:0.45 green:0.46 blue:0.49 alpha:0.75];
		}
		CGContextRef g = UIGraphicsGetCurrentContext();
		CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
		CGFloat r0, g0, b0, a0, r1, g1, b1, a1, r2, g2, b2, a2;
		[hi getRed:&r0 green:&g0 blue:&b0 alpha:&a0];
		[mid getRed:&r1 green:&g1 blue:&b1 alpha:&a1];
		[lo getRed:&r2 green:&g2 blue:&b2 alpha:&a2];
		CGFloat comps[12] = { r0,g0,b0,1, r1,g1,b1,1, r2,g2,b2,1 }, locs[3] = { 0, 0.5, 1 };
		CGGradientRef grad = CGGradientCreateWithColorComponents(rgb, comps, locs, 3);
		BOOL isHalf = (_drawing == HKDrawHalf);
		CGRect br = isHalf ? CGRectMake(0.143 * z, 0.094 * z, 0.724 * z, 1.30 * z)
		                   : CGRectMake(0.299 * z, 0.094 * z, 0.402 * z, 0.812 * z);
		CGFloat bcr = (isHalf ? 0.125 : 0.072) * z;
		CGContextSaveGState(g);
		UIRectClip(CGRectMake(0, 0, z, 0.906 * z));
		UIBezierPath *bpath = [UIBezierPath bezierPathWithRoundedRect:br cornerRadius:bcr];
		CGContextAddPath(g, bpath.CGPath); CGContextClip(g);
		CGContextDrawLinearGradient(g, grad, br.origin, CGPointMake(CGRectGetMaxX(br), isHalf ? 0.95 * z : CGRectGetMaxY(br)), 0);
		bpath.lineWidth = 0.015 * z; [rim setStroke]; [bpath stroke];
		CGContextRestoreGState(g);
		CGGradientRelease(grad);
		CGColorSpaceRelease(rgb);
		CGRect deco = isHalf ? CGRectMake(0.195 * z, 0.145 * z, 0.620 * z, 0.382 * z)
		                     : CGRectMake(0.328 * z, 0.123 * z, 0.344 * z, 0.205 * z);
		UIBezierPath *dp = [UIBezierPath bezierPathWithRoundedRect:deco cornerRadius:(isHalf ? 0.072 : 0.039) * z];
		CGContextSaveGState(g);
		CGContextSetShadowWithColor(g, CGSizeMake(0, (isHalf ? 0.014 : 0.008) * z), (isHalf ? 0.024 : 0.014) * z,
		    [UIColor colorWithWhite:0 alpha:(isLight ? 0.28 : 0.50)].CGColor);
		[[UIColor colorWithRed:0.03 green:0.03 blue:0.035 alpha:1] setFill];
		[dp fill];
		CGContextRestoreGState(g);
		dp.lineWidth = 0.01 * z;
		[[UIColor colorWithWhite:1 alpha:0.20] setStroke];
		[dp stroke];
		CGFloat lx = (isHalf ? 0.309 : 0.391) * z, lr = (isHalf ? 0.068 : 0.037) * z;
		CGFloat ly[2] = { (isHalf ? 0.238 : 0.175) * z, (isHalf ? 0.435 : 0.275) * z };
		for (int i = 0; i < 2; i++) {
			UIBezierPath *ring = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx - lr, ly[i] - lr, lr * 2, lr * 2)];
			[[UIColor colorWithRed:0.10 green:0.10 blue:0.11 alpha:1] setFill]; [ring fill];
			ring.lineWidth = 0.008 * z; [[UIColor colorWithWhite:1 alpha:0.18] setStroke]; [ring stroke];
			CGFloat ir = lr * 0.45;
			[[UIColor colorWithRed:0.01 green:0.01 blue:0.015 alpha:1] setFill];
			[[UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx - ir, ly[i] - ir, ir * 2, ir * 2)] fill];
		}
		[[UIColor colorWithRed:0.03 green:0.03 blue:0.035 alpha:1] setFill];
		[box(isHalf ? 0.244 : 0.355, isHalf ? 0.594 : 0.363, isHalf ? 0.374 : 0.427, isHalf ? 0.642 : 0.389, isHalf ? 0.024 : 0.013) fill];
		[[UIColor colorWithRed:0.97 green:0.93 blue:0.80 alpha:0.95] setFill];
		[dot(isHalf ? 0.422 : 0.454, isHalf ? 0.618 : 0.376, isHalf ? 0.024 : 0.013) fill];
		[[UIColor colorWithWhite:(isLight ? 0.25 : 0.92) alpha:0.65] setFill];
		[box(isHalf ? 0.464 : 0.478, isHalf ? 0.608 : 0.370, isHalf ? 0.548 : 0.526, isHalf ? 0.620 : 0.377, 0.004) fill];
		if (!isHalf) {
			[[UIColor colorWithWhite:(isLight ? 0.25 : 0.92) alpha:0.55] setFill];
			[box(0.448, 0.752, 0.552, 0.770, 0.005) fill];
		}
	} else if (_drawing == HKDrawFrontAod) {
		[[UIColor colorWithRed:0.04 green:0.04 blue:0.05 alpha:1] setFill];
		[box(0.28, 0.08, 0.72, 0.92, 0.09) fill];
		[[UIColor colorWithWhite:0.35 alpha:0.8] setStroke];
		UIBezierPath *f = box(0.28, 0.08, 0.72, 0.92, 0.09);
		f.lineWidth = 0.016 * z; [f stroke];
		[[UIColor colorWithWhite:0.86 alpha:1] setFill];
		[box(0.39, 0.24, 0.61, 0.31, 0.015) fill];
		[[UIColor colorWithWhite:0.55 alpha:0.9] setFill];
		[box(0.42, 0.19, 0.58, 0.218, 0.008) fill];
		[box(0.45, 0.36, 0.55, 0.39, 0.01) fill];
	} else {
		body(0, 0, 1, 1, 0.0252, 0.19, NO);
		[[faint colorWithAlphaComponent:0.6] setFill];
		[box(0.0626, 0.0627, 0.937, 0.618, 0.1) fill];
		[faint setStroke];
		for (int i = 0; i < 2; i++) {
			UIBezierPath *lens = dot(0.209, i == 0 ? 0.209 : 0.472, 0.115);
			lens.lineWidth = 0.0104 * z;
			[lens stroke];
		}
		[line setFill];
		if (_drawing == HKDrawNote) {
			[box(0.5426, 0.1655, 0.725, 0.348, 0.045) fill];
			[box(0.53, 0.378, 0.737, 0.425, 0.01) fill];
			[[line colorWithAlphaComponent:0.7] setFill];
			[box(0.428, 0.451, 0.84, 0.488, 0.01) fill];
		} else {
			UIImage *note = [[UIImage systemImageNamed:@"music.note" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:0.17 * z weight:UIImageSymbolWeightSemibold]]
			    imageWithTintColor:line renderingMode:UIImageRenderingModeAlwaysOriginal];
			[note drawAtPoint:CGPointMake(0.405 * z, 0.125 * z)];
			[[line colorWithAlphaComponent:0.5] setFill];
			[box(0.4, 0.365, 0.555, 0.402, 0.01) fill];
			[line setFill];
			[box(0.4, 0.425, 0.84, 0.445, 0.01) fill];
			[box(0.4, 0.49, 0.687, 0.537, 0.01) fill];
		}
	}
}
@end

// a square card with one of the two styles, a blue frame round the chosen one, its name below
@interface HKStyleCard : UIControl
- (instancetype)initWithDrawing:(HKDrawing)drawing name:(NSString *)name chosen:(BOOL)chosen;
@end

@implementation HKStyleCard
- (instancetype)initWithDrawing:(HKDrawing)drawing name:(NSString *)name chosen:(BOOL)chosen
{
	self = [super initWithFrame:CGRectZero];
	if (self) {
		UIView *frame = [UIView new], *card = [UIView new];
		HKBackView *back = [[HKBackView alloc] initWithDrawing:drawing];
		UILabel *l = [UILabel new];
		frame.layer.cornerRadius = 25;
		frame.layer.cornerCurve = @"continuous";
		frame.layer.borderWidth = chosen ? 3 : 0;
		frame.layer.borderColor = UIColor.systemBlueColor.CGColor;
		card.layer.cornerRadius = 19;
		card.layer.cornerCurve = @"continuous";
		card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
		l.text = name;
		l.textAlignment = NSTextAlignmentCenter;
		l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
		l.textColor = chosen ? UIColor.systemBlueColor : UIColor.labelColor;
		for (UIView *v in @[ frame, card, back, l ]) {
			v.translatesAutoresizingMaskIntoConstraints = NO;
			v.userInteractionEnabled = NO;
			[self addSubview:v];
		}
		[NSLayoutConstraint activateConstraints:@[
			[frame.topAnchor constraintEqualToAnchor:self.topAnchor], [frame.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
			[frame.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], [frame.heightAnchor constraintEqualToAnchor:frame.widthAnchor],
			[card.topAnchor constraintEqualToAnchor:frame.topAnchor constant:6.5], [card.leadingAnchor constraintEqualToAnchor:frame.leadingAnchor constant:6.5],
			[card.trailingAnchor constraintEqualToAnchor:frame.trailingAnchor constant:-6.5], [card.bottomAnchor constraintEqualToAnchor:frame.bottomAnchor constant:-6.5],
			[back.topAnchor constraintEqualToAnchor:card.topAnchor], [back.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
			[back.leadingAnchor constraintEqualToAnchor:card.leadingAnchor], [back.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
			[l.topAnchor constraintEqualToAnchor:frame.bottomAnchor constant:9], [l.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
			[l.trailingAnchor constraintEqualToAnchor:self.trailingAnchor], [l.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
		]];
		self.isAccessibilityElement = YES;
		self.accessibilityLabel = name;
		self.accessibilityTraits = UIAccessibilityTraitButton | (chosen ? UIAccessibilityTraitSelected : 0);
	}
	return self;
}
@end

// a row's picture in the way of the others: a symbol on a coloured square
static UIImage *
symbol_icon(NSString *symbol, UIColor *under)
{
	const CGFloat z = REAR_ICON_PT;
	return [[[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(z, z)] imageWithActions:^(UIGraphicsImageRendererContext *c) {
		(void)c;
		[under setFill];
		[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, z, z) cornerRadius:0.235 * z] fill];
		UIImage *s = [[UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:0.55 * z weight:UIImageSymbolWeightMedium]]
		    imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
		[s drawInRect:CGRectMake((z - s.size.width) / 2, (z - s.size.height) / 2, s.size.width, s.size.height)];
	}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

// a push onto Settings' stack from a page of ours; a sheet where SwiftUI drops it
static void
push_ours(UIViewController *from, UIViewController *page)
{
	UINavigationController *nav = from.navigationController;
	if (nav == nil || nav.transitionCoordinator != nil) {
		return;
	}
	page.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
	use_default_coordinators(page);
	hook_stack();
	push_direct(nav, page, YES);
	dispatch_async(dispatch_get_main_queue(), ^{
		if (page.parentViewController == nil && ![nav.viewControllers containsObject:page]) {
			say(@"SwiftUI dropped %@", page.title);
			[HKTweaksTarget present:page over:from sender:from.view];
		}
	});
}

// a page is a list of groups: { rows, header, footer }; a row: { title, detail, icon, a view at its end, what a tap does }
@interface HKRow : NSObject
@property (nonatomic, copy) NSString *title, *detail;
@property (nonatomic, strong) UIImage *icon;
@property (nonatomic, strong) UIView *end, *whole;
@property (nonatomic, copy) void (^tap)(void);
@property (nonatomic) BOOL arrow, bare;                    // bare: on the page itself, no card, no line
@end
@implementation HKRow
@end

@interface HKGroup : NSObject
@property (nonatomic, copy) NSString *header, *footer;
@property (nonatomic, strong) NSMutableArray<HKRow *> *rows;
@end
@implementation HKGroup
@end

@interface HKRearController : UITableViewController
- (instancetype)initWithPage:(HKRearPage)page;
@end

@implementation HKRearController {
	HKRearPage _page;
	BOOL _zh;
	NSArray<HKGroup *> *_groups;
}

- (instancetype)initWithPage:(HKRearPage)page
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_page = page;
		_zh = chinese();
		self.title = rear_page_title(page);
	}
	return self;
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	[self build];
}

- (HKGroup *)group:(NSArray<HKRow *> *)rows header:(NSString *)header footer:(NSString *)footer
{
	HKGroup *g = [HKGroup new];
	g.rows = [rows mutableCopy];
	g.header = header;
	g.footer = footer;
	return g;
}

- (HKRow *)row:(NSString *)title
{
	HKRow *r = [HKRow new];
	r.title = title;
	return r;
}

- (HKRow *)row:(NSString *)title on:(BOOL)on changed:(void (^)(BOOL))changed
{
	HKRow *r = [self row:title];
	UISwitch *s = [UISwitch new];
	s.on = on;
	__weak UISwitch *ws = s;
	[s addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		changed(ws.isOn);
	}] forControlEvents:UIControlEventValueChanged];
	r.end = s;
	return r;
}

- (HKRow *)row:(NSString *)title option:(NSString *)key otherwise:(BOOL)otherwise
{
	return [self row:title on:rear_option(key, otherwise) changed:^(BOOL on) {
		rear_option_set(key, on);
	}];
}

- (HKRow *)row:(NSString *)title detail:(NSString *)detail option:(NSString *)key otherwise:(BOOL)otherwise
{
	HKRow *r = [self row:title option:key otherwise:otherwise];
	r.detail = detail;
	return r;
}

// the drawing at the top of a page and the text under it
- (HKGroup *)drawing:(HKDrawing)drawing text:(NSString *)text
{
	UIView *all = [UIView new];
	HKBackView *back = [[HKBackView alloc] initWithDrawing:drawing];
	UILabel *l = [UILabel new];
	l.text = text;
	l.numberOfLines = 0;
	l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
	l.textColor = UIColor.secondaryLabelColor;
	for (UIView *v in @[ back, l ]) {
		v.translatesAutoresizingMaskIntoConstraints = NO;
		[all addSubview:v];
	}
	[NSLayoutConstraint activateConstraints:@[
		[back.topAnchor constraintEqualToAnchor:all.topAnchor constant:8], [back.centerXAnchor constraintEqualToAnchor:all.centerXAnchor],
		[back.widthAnchor constraintEqualToConstant:196], [back.heightAnchor constraintEqualToConstant:196],
		[l.topAnchor constraintEqualToAnchor:back.bottomAnchor constant:18], [l.leadingAnchor constraintEqualToAnchor:all.leadingAnchor constant:8],
		[l.trailingAnchor constraintEqualToAnchor:all.trailingAnchor constant:-8], [l.bottomAnchor constraintEqualToAnchor:all.bottomAnchor],
	]];
	HKRow *r = [HKRow new];
	r.whole = all;
	r.bare = YES;
	return [self group:@[ r ] header:nil footer:nil];
}

- (HKRow *)rowTo:(HKRearPage)page
{
	HKRow *r = [self row:rear_title(page)];
	__weak HKRearController *me = self;
	r.icon = rear_icon(page);
	r.arrow = YES;
	r.tap = ^{
		push_ours(me, [[HKRearController alloc] initWithPage:page]);
	};
	return r;
}

// a value at the row's end that opens a menu, as in Apple's own pages
- (HKRow *)row:(NSString *)title value:(int)now of:(NSArray<NSNumber *> *)values text:(NSString *(^)(int))text chosen:(void (^)(int))chosen
{
	HKRow *r = [self row:title];
	NSMutableArray *options = [NSMutableArray array];
	__weak HKRearController *me = self;
	for (NSNumber *v in values) {
		UIAction *a = [UIAction actionWithTitle:text(v.intValue) image:nil identifier:nil handler:^(UIAction *x) {
			(void)x;
			chosen(v.intValue);
			[me build];
		}];
		a.state = v.intValue == now ? UIMenuElementStateOn : UIMenuElementStateOff;
		[options addObject:a];
	}
	UIButtonConfiguration *c = [UIButtonConfiguration plainButtonConfiguration];
	c.title = text(now);
	c.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"
	                  withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightMedium]];
	c.imagePlacement = NSDirectionalRectEdgeTrailing;
	c.imagePadding = 5;
	c.baseForegroundColor = UIColor.secondaryLabelColor;
	c.contentInsets = NSDirectionalEdgeInsetsMake(8, 12, 8, 0);
	c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *in) {
		NSMutableDictionary *o = [in mutableCopy];
		o[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
		return o;
	};
	UIButton *b = [UIButton buttonWithConfiguration:c primaryAction:nil];
	b.menu = [UIMenu menuWithTitle:@"" children:options];
	b.showsMenuAsPrimaryAction = YES;
	[b sizeToFit];
	r.end = b;
	return r;
}

- (NSString *)secondsText:(int)secs
{
	if (secs == 0) {
		return _zh ? @"永不" : @"Never";
	}
	if (secs % 60 == 0) {
		int m = secs / 60;
		return [NSString stringWithFormat:_zh ? @"%d 分钟" : m == 1 ? @"%d minute" : @"%d minutes", m];
	}
	return [NSString stringWithFormat:_zh ? @"%d 秒" : @"%d seconds", secs];
}

// the slider as Control Center's: 8..4095 on a squared curve, live in the kernel, kept when the finger lifts
- (HKRow *)brightnessRow
{
	HKRow *r = [HKRow new];
	UISlider *s = [UISlider new];
	NSNumber *kept = [NSDictionary dictionaryWithContentsOfFile:REAR_PREFS_FILE][@"brightness"];
	int level = rear_sysctl_get("kern.hakios.rear_brightness", 0x300);
	BOOL own = !rear_option(@"autoBrightness", YES) && [kept isKindOfClass:[NSNumber class]];
	s.value = own ? kept.floatValue : sqrtf(MAX(0, level - 8) / 4087.0f);
	__weak UISlider *ws = s;
	__weak HKRearController *me = self;
	[s addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		float v = ws.value;
		rear_sysctl_set("kern.hakios.rear_brightness", 8 + (int)lroundf(4087.0f * v * v));
	}] forControlEvents:UIControlEventValueChanged];
	[s addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		NSMutableDictionary *d = [NSMutableDictionary dictionaryWithContentsOfFile:REAR_PREFS_FILE] ?: [NSMutableDictionary dictionary];
		d[@"brightness"] = @(ws.value);
		[d writeToFile:REAR_PREFS_FILE atomically:YES];
		if (rear_option(@"autoBrightness", YES)) {               // chosen by hand: it is to stay so
			rear_option_set(@"autoBrightness", NO);
			[me build];
		}
	}] forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
	r.whole = s;
	return r;
}

- (NSArray<HKGroup *> *)mainGroups
{
	HKRow *head = [self row:rear_title(HKRearBrightness)];
	head.icon = rear_icon(HKRearBrightness);
	return @[ [self group:@[ [self rowTo:HKRearManage], [self rowTo:HKRearNotes], [self rowTo:HKRearAlwaysOn], [self rowTo:HKRearShot],
	                         [self rowTo:HKRearAbout] ] header:nil footer:nil],
	    [self group:@[ head, [self brightnessRow],
	                   [self row:_zh ? @"自动调节亮度" : @"Adjust brightness automatically" option:@"autoBrightness" otherwise:YES],
	                   [self row:_zh ? @"阳光模式" : @"Sunlight mode"
	                      detail:_zh ? @"在强光环境下调节亮度，避免屏幕过暗" : @"Adjust brightness to strong ambient light to prevent the screen from going too dark"
	                      option:@"sunlight" otherwise:NO] ] header:nil footer:nil] ];
}

- (NSArray<HKGroup *> *)manageGroups
{
	HKRow *music = [self row:_zh ? @"音乐服务" : @"Music service" option:@"music" otherwise:YES];
	HKRow *charging = [self row:_zh ? @"充电" : @"Charging" option:@"charging" otherwise:YES];
	HKRow *timer = [self row:_zh ? @"计时器" : @"Timer" option:@"timer" otherwise:YES];
	HKRow *focus = [self row:_zh ? @"番茄钟" : @"Focus timer" option:@"focus" otherwise:YES];
	HKRow *lyrics = [self row:_zh ? @"在线查找歌词" : @"Look up lyrics online" on:rear_read_net_lyrics_enabled() changed:^(BOOL on) {
		rear_save_net_lyrics_enabled(on);
	}];
	music.icon = symbol_icon(@"music.note", UIColor.systemPinkColor);
	charging.icon = symbol_icon(@"bolt.fill", UIColor.systemGreenColor);
	timer.icon = symbol_icon(@"timer", UIColor.systemOrangeColor);
	focus.icon = symbol_icon(@"hourglass", UIColor.systemRedColor);
	lyrics.detail = _zh ? @"会把当前歌曲的歌手、专辑和歌词行发送到 music.163.com"
	                    : @"Sends the artist, album, and current line of the song to music.163.com";
	return @[ [self drawing:HKDrawPages text:_zh ? @"在背屏上向左或向右轻扫，可切换所选页面。时钟始终显示。"
	                                            : @"Swipe left or right on the rear display to use selected pages. The clock is always there."],
	    [self group:@[ music, charging, timer, focus ] header:_zh ? @"页面" : @"Pages" footer:nil],
	    [self group:@[ lyrics ] header:nil footer:nil] ];
}

- (NSArray<HKGroup *> *)alwaysOnGroups
{
	BOOL zh = _zh;
	int gate = rear_sysctl_get("kern.hakios.rear_face_gate", 0);
	HKRow *where = [self row:zh ? @"保持亮屏" : @"Stay on" value:gate of:@[ @0, @1, @2 ] text:^NSString *(int mode) {
		return mode == 1 ? (zh ? @"仅反面朝上时" : @"Only when face down") : mode == 2 ? (zh ? @"正面朝上时除外" : @"Except when face up")
		    : (zh ? @"任意朝向" : @"In any position");
	} chosen:^(int mode) {
		rear_sysctl_set("kern.hakios.rear_face_gate", mode);
		// (kept: reard tells the kernel again after a restart)
		[[NSString stringWithFormat:@"%d\n", mode] writeToFile:REAR_GATE_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
		say(@"rear settings: face_gate = %d", mode);
	}];
	__weak HKRearController *me = self;
	HKRow *after = [self row:zh ? @"自动关闭" : @"Turn off after" value:rear_read_timeout() of:@[ @5, @10, @15, @30, @60, @180, @0 ]
	    text:^NSString *(int secs) {
		return [me secondsText:secs];
	} chosen:^(int secs) {
		rear_save_timeout(secs);
	}];
	return @[ [self group:@[ [self row:zh ? @"背屏息屏显示" : @"Rear display AOD" option:@"alwaysOn" otherwise:YES],
	                         [self row:zh ? @"智能显示" : @"Smart display"
	                            detail:zh ? @"使用正面屏幕时，背屏会在一段时间后自动关闭，以节省电量"
	                                      : @"When the front display is in use, the rear display will turn off automatically after a while to save battery"
	                            option:@"smart" otherwise:NO] ] header:nil footer:nil],
	    [self group:@[ where, after ] header:nil
	         footer:gate != 0 ? (zh ? @"处于其他朝向时，即使正在播放音乐或计时，背屏也会按上面的时间关闭。"
	                               : @"In any other position, the rear display turns off after this time, even with music playing or a timer running.") : nil] ];
}

- (HKRow *)styleRow
{
	UIStackView *both = [UIStackView new];
	both.distribution = UIStackViewDistributionFillEqually;
	both.spacing = 10;
	BOOL whole = rear_option(@"screenshotWhole", NO);
	__weak HKRearController *me = self;
	for (int i = 0; i < 2; i++) {
		HKStyleCard *card = [[HKStyleCard alloc] initWithDrawing:i == 0 ? HKDrawHalf : HKDrawWhole
		                                                    name:i == 0 ? (_zh ? @"半机身" : @"Half case") : (_zh ? @"完整背面" : @"Entire back")
		                                                  chosen:whole == (i == 1)];
		[card addAction:[UIAction actionWithHandler:^(UIAction *a) {
			(void)a;
			rear_option_set(@"screenshotWhole", i == 1);
			[me build];
		}] forControlEvents:UIControlEventTouchUpInside];
		[both addArrangedSubview:card];
	}
	HKRow *r = [HKRow new];
	r.whole = both;
	r.bare = YES;
	return r;
}

- (HKRow *)colorRow
{
	UIStackView *row = [UIStackView new];
	row.distribution = UIStackViewDistributionFillEqually;
	row.spacing = 6;
	NSString *cur = rear_option_str(@"screenshotColor", @"auto");
	NSArray<NSDictionary *> *opts = @[
		@{ @"id": @"auto",   @"zh": @"自动",   @"en": @"Auto",   @"c": [UIColor colorWithRed:0.35 green:0.36 blue:0.40 alpha:1] },
		@{ @"id": @"black",  @"zh": @"黑色",   @"en": @"Black",  @"c": [UIColor colorWithRed:0.20 green:0.21 blue:0.23 alpha:1] },
		@{ @"id": @"white",  @"zh": @"白色",   @"en": @"White",  @"c": [UIColor colorWithRed:0.93 green:0.94 blue:0.95 alpha:1] },
		@{ @"id": @"purple", @"zh": @"冷烟紫", @"en": @"Purple", @"c": [UIColor colorWithRed:0.49 green:0.47 blue:0.55 alpha:1] },
		@{ @"id": @"green",  @"zh": @"森野绿", @"en": @"Green",  @"c": [UIColor colorWithRed:0.22 green:0.29 blue:0.25 alpha:1] },
		@{ @"id": @"orange", @"zh": @"琥珀橙", @"en": @"Orange", @"c": [UIColor colorWithRed:0.78 green:0.53 blue:0.32 alpha:1] },
	];
	__weak HKRearController *me = self;
	for (NSDictionary *o in opts) {
		NSString *cid = o[@"id"];
		BOOL sel = [cur isEqualToString:cid];
		UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
		b.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
		b.layer.cornerRadius = 12;
		b.layer.borderWidth = sel ? 2.0 : 0.75;
		b.layer.borderColor = (sel ? [UIColor systemBlueColor] : [UIColor separatorColor]).CGColor;
		UIStackView *vs = [UIStackView new];
		vs.axis = UILayoutConstraintAxisVertical;
		vs.alignment = UIStackViewAlignmentCenter;
		vs.spacing = 4;
		vs.userInteractionEnabled = NO;
		vs.translatesAutoresizingMaskIntoConstraints = NO;
		UIView *dot = [UIView new];
		dot.backgroundColor = o[@"c"];
		dot.layer.cornerRadius = 11;
		dot.layer.borderWidth = 0.75;
		dot.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.18].CGColor;
		dot.translatesAutoresizingMaskIntoConstraints = NO;
		[dot.widthAnchor constraintEqualToConstant:22].active = YES;
		[dot.heightAnchor constraintEqualToConstant:22].active = YES;
		UILabel *lbl = [UILabel new];
		lbl.text = _zh ? o[@"zh"] : o[@"en"];
		lbl.font = [UIFont systemFontOfSize:11 weight:(sel ? UIFontWeightSemibold : UIFontWeightRegular)];
		lbl.textColor = sel ? [UIColor labelColor] : [UIColor secondaryLabelColor];
		[vs addArrangedSubview:dot];
		[vs addArrangedSubview:lbl];
		[b addSubview:vs];
		[NSLayoutConstraint activateConstraints:@[
			[b.heightAnchor constraintEqualToConstant:58],
			[vs.centerXAnchor constraintEqualToAnchor:b.centerXAnchor],
			[vs.centerYAnchor constraintEqualToAnchor:b.centerYAnchor],
		]];
		[b addAction:[UIAction actionWithHandler:^(UIAction *a) {
			(void)a;
			rear_option_set_str(@"screenshotColor", cid);
			[me build];
		}] forControlEvents:UIControlEventTouchUpInside];
		[row addArrangedSubview:b];
	}
	HKRow *r = [HKRow new];
	r.whole = row;
	r.bare = YES;
	return r;
}

- (NSArray<HKGroup *> *)shotGroups
{
	__weak HKRearController *me = self;
	BOOL on = rear_option(@"screenshot", YES), framed = rear_option(@"screenshotCase", YES);
	NSMutableArray *groups = [NSMutableArray array];
	HKRow *shot = [self row:rear_title(HKRearShot) on:on changed:^(BOOL v) {
		rear_option_set(@"screenshot", v);
		[me performSelector:@selector(build) withObject:nil afterDelay:0.35];     // (after the switch's own movement)
	}];
	shot.detail = _zh ? @"三指下滑即可截取背屏" : @"Swipe down with three fingers to take a rear display screenshot";
	[groups addObject:[self group:@[ shot ] header:nil footer:nil]];
	if (on) {
		HKRow *with = [self row:_zh ? @"带壳截屏" : @"Screenshot with case" on:framed changed:^(BOOL v) {
			rear_option_set(@"screenshotCase", v);
			[me performSelector:@selector(build) withObject:nil afterDelay:0.35];
		}];
		with.detail = _zh ? @"显示所选的截屏样式" : @"Display the selected screenshot style";
		[groups addObject:[self group:@[ with ] header:nil footer:nil]];
	}
	if (on && framed) {
		[groups addObject:[self group:@[ [self styleRow] ] header:_zh ? @"截屏样式" : @"Screenshot style" footer:nil]];
		[groups addObject:[self group:@[ [self colorRow] ]
		                       header:_zh ? @"机身颜色" : @"Phone finish"
		                       footer:_zh ? @"配色参考小米 17 Pro Max 官方机身色（自动模式默认黑色）。" : @"Matches official Xiaomi 17 Pro Max finishes (Auto defaults to Black)."]];
	}
	return groups;
}

- (NSArray<HKGroup *> *)aboutGroups
{
	NSArray *all = _zh ? @[ @[ @"唤醒", @"轻点两下背屏。" ], @[ @"切换页面", @"向左或向右轻扫。" ], @[ @"调暗", @"轻点两下空白处。" ],
	                        @[ @"截屏", @"用三根手指向下轻扫。" ], @[ @"开关背屏", @"使用控制中心里的背屏按钮。按住可调节亮度。" ] ]
	                   : @[ @[ @"Wake", @"Double-tap the rear display." ], @[ @"Switch pages", @"Swipe left or right." ],
	                        @[ @"Dim", @"Double-tap an empty area." ], @[ @"Take a screenshot", @"Swipe down with three fingers." ],
	                        @[ @"Turn on or off", @"Use the Rear Display button in Control Center. Touch and hold it to change the brightness." ] ];
	NSMutableArray *rows = [NSMutableArray array];
	for (NSArray *t in all) {
		HKRow *r = [self row:t[0]];
		r.detail = t[1];
		[rows addObject:r];
	}
	return @[ [self group:rows header:nil footer:nil] ];
}

- (NSArray<HKGroup *> *)accessGroups
{
	HKRow *recRow = [HKRow new];
	recRow.title = _zh ? @"录音文件" : @"Recordings";
	recRow.arrow = YES;
	__weak typeof(self) weakSelf = self;
	recRow.tap = ^{
		__strong typeof(weakSelf) s = weakSelf;
		if (s) {
			push_ours(s, [[HKRecordingsController alloc] initWithChinese:s->_zh]);
		}
	};
	return @[ [self group:@[
		[self row:_zh ? @"返回手势" : @"Back gesture" on:edge_back_on() changed:^(BOOL on) { edge_back_set(on); }],
		[self row:_zh ? @"悬浮球" : @"Quick ball" on:edge_tool_on(@"quickBall") changed:^(BOOL on) { edge_tool_set(@"quickBall", on); }],
		[self row:_zh ? @"侧边工具箱" : @"Side toolbox" on:edge_tool_on(@"sideToolbox") changed:^(BOOL on) { edge_tool_set(@"sideToolbox", on); }],
	] header:nil footer:nil], [self group:@[
		[self row:_zh ? @"锁屏时双击熄灭屏幕" : @"Double tap to turn off screen when device is locked" on:edge_tool_on(@"doubleTapSleep") changed:^(BOOL on) { edge_tool_set(@"doubleTapSleep", on); }],
		[self row:_zh ? @"音量减 + 电源键截屏" : @"Volume Down + Power screenshot" on:edge_tool_on(@"volDownPowerShot") changed:^(BOOL on) { edge_tool_set(@"volDownPowerShot", on); }],
	] header:nil footer:nil], [self group:@[
		[self row:_zh ? @"长按音量下键开关手电筒" : @"Hold Volume Down for flashlight" on:edge_tool_on(@"volDownLongTorch") changed:^(BOOL on) { edge_tool_set(@"volDownLongTorch", on); }],
		[self row:_zh ? @"长按音量上键开关录音" : @"Hold Volume Up to record audio" on:edge_tool_on(@"volUpLongRecord") changed:^(BOOL on) { edge_tool_set(@"volUpLongRecord", on); }],
		recRow,
	] header:_zh ? @"按键快捷方式" : @"Button Shortcuts"
	   footer:_zh ? @"仅在音量条未显示时触发；先短按音量后再长按不会误触发。录音保存在“文件 > 我的 iPhone > 录音”。"
	              : @"Triggers only when the volume bar is not shown; tapping volume first prevents accidental triggers. Saved under Files > On My iPhone > 录音."], [self group:@[
		[self row:_zh ? @"自定义灵动岛动画" : @"Custom Dynamic Island animation" on:edge_tool_on(@"islandAnimation") changed:^(BOOL on) { edge_tool_set(@"islandAnimation", on); }],
		[self row:_zh ? @"解锁成功锁头变绿" : @"Green padlock on unlock" on:edge_tool_on(@"islandGreenLock") changed:^(BOOL on) { edge_tool_set(@"islandGreenLock", on); }],
	] header:nil footer:nil] ];
}

- (NSArray<HKGroup *> *)cameraGroups
{
	BOOL zh = _zh;
	NSMutableArray<HKRow *> *rows = [NSMutableArray array];
	for (NSArray<NSString *> *t in zh ? @[
		@[ @"切换至背屏相机", @"打开“相机”，然后在背屏上向右滑动。" ],
		@[ @"更换模式", @"在背屏上向左或向右滑动，或轻点模式名称。" ],
		@[ @"倒计时", @"轻点计时器选择 3 秒或 10 秒，然后轻点快门。" ],
		@[ @"切换回正面屏幕", @"在正面屏幕上向右滑动，或轻点背屏顶部的箭头。" ] ] : @[
		@[ @"Switch to rear display camera", @"Open Camera, then swipe right on the rear display." ],
		@[ @"Change the mode", @"Swipe left or right on the rear display, or tap the name of a mode." ],
		@[ @"Timer", @"Tap the timer to choose 3 or 10 seconds, then tap the shutter." ],
		@[ @"Switch to front display camera", @"Slide right on the front display, or tap the arrow at the top of the rear display." ] ]) {
		HKRow *r = [HKRow new];
		r.title = t[0];
		r.detail = t[1];
		[rows addObject:r];
	}
	return @[ [self group:@[ [self row:zh ? @"背屏相机" : @"Rear display camera"
	                            detail:zh ? @"使用主摄像头自拍时，在背屏上查看自己"
	                                      : @"See yourself on the rear display while you take photos and videos with the main cameras"
	                            option:@"camera" otherwise:NO] ] header:nil footer:nil],
	    [self group:rows header:nil footer:nil] ];
}

- (NSArray<HKGroup *> *)frontAodGroups
{
	BOOL zh = _zh;
	BOOL nativeOn = rear_option(@"nativeFrontAod", YES);
	int aodTimeout = rear_option_int(@"frontAodTimeout", 30);
	/* Ensure legacy mock AOD overlay stays disabled and cleared. */
	if (rear_option(@"legacyFrontAod", NO)) {
		rear_option_set(@"legacyFrontAod", NO);
	}
	rear_sysctl_set("hw.backlight.aod", 0);
	HKRow *on = [self row:zh ? @"息屏显示" : @"Always-On Display" on:nativeOn changed:^(BOOL v) {
		rear_option_set(@"nativeFrontAod", v);
		rear_option_set(@"legacyFrontAod", NO);
		rear_sysctl_set("hw.backlight.aod", 0);
		rear_sysctl_set("hw.backlight.native_aod", v ? 1 : 0);
		notify_post("com.ioshyper.front_aod.changed");
	}];
	__weak HKRearController *me = self;
	HKRow *after = [self row:zh ? @"定时自动黑屏" : @"Auto turn off" value:aodTimeout of:@[ @10, @15, @30, @60, @180, @300, @0 ]
	    text:^NSString *(int secs) {
		if (secs == 0) {
			return zh ? @"永不（全天候）" : @"Never (All-day)";
		}
		return [me secondsText:secs];
	} chosen:^(int secs) {
		rear_option_set_val(@"frontAodTimeout", @(secs));
		rear_sysctl_set("hw.backlight.aod_timeout", secs);
		notify_post("com.ioshyper.front_aod.changed");
	}];
	return @[
		[self drawing:HKDrawFrontAod text:zh ? @"控制原生 iOS 锁屏息屏显示。可设置定时自动黑屏以兼顾看时间与省电，无需全天候常亮。"
		                                      : @"Controls native iOS Always-On Display. Set an auto-off timer to turn the panel fully dark instead of staying on all day."],
		[self group:@[ on, after ] header:nil footer:zh ? @"息屏后按设定时间自动完全灭屏；轻点屏幕或按电源键即可再次唤醒。选择“永不”则保持全天候息屏显示。"
		                                                 : @"Automatically turns the OLED panel fully off after the chosen duration in AOD; tap or press the side button to wake."],
	];
}

- (void)build
{
	switch (_page) {
	case HKRearCamera: _groups = [self cameraGroups]; break;
	case HKRearManage: _groups = [self manageGroups]; break;
	case HKRearNotes:
		_groups = @[ [self drawing:HKDrawNote text:_zh ? @"开启后，手机锁定时可在背屏上查看锁屏通知。只有当 App 的通知预览设为“始终”时才显示内容。"
		                                                 : @"Turn on to get Lock Screen notifications on the rear display while the device is locked. The text appears only for apps whose previews are set to Always."],
		    [self group:@[ [self row:rear_page_title(HKRearNotes) option:@"notifications" otherwise:NO] ] header:nil footer:nil] ];
		break;
	case HKRearAlwaysOn: _groups = [self alwaysOnGroups]; break;
	case HKRearShot: _groups = [self shotGroups]; break;
	case HKRearAbout: _groups = [self aboutGroups]; break;
	case HKRearFrontAod: _groups = [self frontAodGroups]; break;
	case HKAccess: _groups = [self accessGroups]; break;
	default: _groups = [self mainGroups]; break;
	}
	[self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return (NSInteger)_groups.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	return (NSInteger)_groups[(NSUInteger)section].rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	return _groups[(NSUInteger)section].header;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	return _groups[(NSUInteger)section].footer;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	HKRow *r = _groups[(NSUInteger)indexPath.section].rows[(NSUInteger)indexPath.row];
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:r.detail != nil ? UITableViewCellStyleSubtitle : UITableViewCellStyleDefault
	                                               reuseIdentifier:nil];     // (a few rows)
	cell.selectionStyle = r.tap != nil ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
	if (r.whole != nil) {
		UIView *v = r.whole, *in = cell.contentView;
		if (r.bare) {
			cell.backgroundConfiguration = [UIBackgroundConfiguration clearConfiguration];
		}
		v.translatesAutoresizingMaskIntoConstraints = NO;
		[in addSubview:v];
		[NSLayoutConstraint activateConstraints:@[
			[v.leadingAnchor constraintEqualToAnchor:r.bare ? in.leadingAnchor : in.layoutMarginsGuide.leadingAnchor],
			[v.trailingAnchor constraintEqualToAnchor:r.bare ? in.trailingAnchor : in.layoutMarginsGuide.trailingAnchor],
			[v.topAnchor constraintEqualToAnchor:in.topAnchor constant:8],
			[v.bottomAnchor constraintEqualToAnchor:in.bottomAnchor constant:-8],
		]];
		return cell;
	}
	cell.textLabel.text = r.title;
	cell.textLabel.numberOfLines = 0;
	cell.detailTextLabel.text = r.detail;
	cell.detailTextLabel.numberOfLines = 0;
	cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
	cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
	cell.imageView.image = r.icon;
	cell.accessoryView = r.end;
	if (r.arrow) {
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
	}
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	HKRow *r = _groups[(NSUInteger)indexPath.section].rows[(NSUInteger)indexPath.row];
	if (r.tap != nil) {
		r.tap();
	}
}
@end

// ---------- Xiaomi ----------

typedef NS_ENUM(NSInteger, HKPart) { HKPartHyperOS, HKPartRear, HKPartCamera, HKPartFrontAod, HKPartAccess, HKPartFreeform, HKPartIR, HKPartJIT, HKPartDiag };

static UIImage *
xiaomi_tool_icon(UIColor *bg, NSString *symbolName)
{
	const CGFloat z = REAR_ICON_PT;
	return [[[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(z, z)] imageWithActions:^(UIGraphicsImageRendererContext *c) {
		(void)c;
		[bg setFill];
		[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, z, z) cornerRadius:0.235 * z] fill];
		UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:0.56 * z weight:UIImageSymbolWeightMedium];
		UIImage *s = [[UIImage systemImageNamed:symbolName withConfiguration:cfg]
		    imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
		if (s) {
			[s drawInRect:CGRectMake((z - s.size.width) / 2, (z - s.size.height) / 2, s.size.width, s.size.height)];
		}
	}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

// JIT: the applications that may run code of their own. One executable's name per line, in this file and in the kernel
// (kern.hakios.jit_apps, drivers/board/jit_apps.c); SpringBoard hands the kernel the file after a start (components/rear/sb_rear.c).
#define JIT_FILE @"/var/mobile/Library/Preferences/com.ioshyper.jit-apps"

static NSMutableOrderedSet<NSString *> *
jit_apps(void)
{
	NSString *t = [NSString stringWithContentsOfFile:JIT_FILE encoding:NSUTF8StringEncoding error:nil];
	NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
	for (NSString *line in [t componentsSeparatedByString:@"\n"]) {
		if (line.length > 0) {
			[set addObject:line];
		}
	}
	return set;
}

static BOOL
jit_set(NSString *name, BOOL on)
{
	NSMutableOrderedSet *set = jit_apps();
	if (on) {
		[set addObject:name];
	} else {
		[set removeObject:name];
	}
	NSString *t = [set.array componentsJoinedByString:@"\n"];
	const char *c = t.UTF8String;
	if (sysctlbyname("kern.hakios.jit_apps", NULL, NULL, (void *)c, strlen(c) + 1) != 0) {
		say(@"xiaomi: JIT for %@: the kernel says %d", name, errno);
		return NO;
	}
	return [t writeToFile:JIT_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

@interface HKJITController : UITableViewController
@end

@implementation HKJITController {
	NSArray<NSArray *> *_apps;              // name, executable, identifier
	NSSet<NSString *> *_on;
	BOOL _zh;
}

- (instancetype)init
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_zh = chinese();
		self.title = @"JIT";
	}
	return self;
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	NSMutableArray *apps = [NSMutableArray array];
	Class ws = objc_getClass("LSApplicationWorkspace");
	id space = [ws respondsToSelector:sel_registerName("defaultWorkspace")] ? ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("defaultWorkspace")) : nil;
	SEL of = sel_registerName("applicationsOfType:");
	NSArray *all = [space respondsToSelector:of] ? ((id (*)(id, SEL, unsigned long))objc_msgSend)(space, of, 0) : nil;      // (0: installed by the owner)
	for (id app in all) {
		NSString *(^text)(const char *) = ^NSString *(const char *name) {
			SEL s = sel_registerName(name);
			id v = [app respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(app, s) : nil;
			return [v isKindOfClass:NSString.class] && [v length] > 0 ? v : nil;
		};
		NSString *program = text("bundleExecutable"), *name = text("localizedName") ?: program, *ident = text("applicationIdentifier");
		if (program != nil && ident != nil && ![program containsString:@"\n"]) {
			[apps addObject:@[ name, program, ident ]];
		}
	}
	[apps sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
		return [a[0] localizedStandardCompare:b[0]];
	}];
	_apps = apps;
	_on = jit_apps().set;
	say(@"xiaomi: JIT: %lu application(s), %lu on", (unsigned long)apps.count, (unsigned long)_on.count);
	[self.tableView reloadData];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	(void)section;
	return (NSInteger)_apps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	(void)section;
	return _zh ? @"允许使用 JIT 的 App" : @"Allow JIT in Apps";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	(void)section;
	return _zh ? @"JIT 允许 App 运行自行生成的代码，模拟器通常需要它。这会降低该 App 的安全保护，请仅为你信任的 App 开启。更改会在下次打开该 App 时生效。"
	           : @"JIT lets an app run code that it creates itself. Emulators often need it. It lowers the protection of that app, so turn it on only for apps you trust. Changes apply the next time you open the app.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"jit"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"jit"];
	NSArray *app = _apps[(NSUInteger)indexPath.row];
	NSString *program = app[1];
	SEL icon = sel_registerName("_applicationIconImageForBundleIdentifier:format:scale:");
	cell.textLabel.text = app[0];
	cell.imageView.image = [UIImage respondsToSelector:icon]
	    ? ((id (*)(id, SEL, id, int, CGFloat))objc_msgSend)(UIImage.class, icon, app[2], 0, UIScreen.mainScreen.scale) : nil;       // (0: the size of a Settings row)
	cell.selectionStyle = UITableViewCellSelectionStyleNone;
	UISwitch *s = [UISwitch new];
	s.on = [_on containsObject:program];
	__weak UISwitch *ws = s;
	__weak HKJITController *me = self;
	[s addAction:[UIAction actionWithHandler:^(UIAction *a) {
		(void)a;
		if (!jit_set(program, ws.isOn)) {
			[ws setOn:!ws.isOn animated:YES];
		}
		HKJITController *c = me;
		if (c != nil) {
			c->_on = jit_apps().set;
		}
	}] forControlEvents:UIControlEventValueChanged];
	cell.accessoryView = s;
	return cell;
}
@end

@interface HKXiaomiController : UITableViewController
@end

@implementation HKXiaomiController {
	NSArray<NSArray<NSNumber *> *> *_parts;         // the groups, and the rows in each
	BOOL _zh;
}

- (instancetype)init
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		NSMutableArray *parts = [NSMutableArray arrayWithObject:@[ @(HKPartHyperOS) ]];
		NSMutableArray *pages = [NSMutableArray array];
		if (rear_sysctl_get("kern.hakios.rear_face_gate", -1) >= 0) {
			[pages addObjectsFromArray:@[ @(HKPartRear), @(HKPartCamera) ]];
		}
		if (rear_sysctl_get("hw.backlight.aod", -1) >= 0) {
			[pages addObject:@(HKPartFrontAod)];
		}
		if (rear_sysctl_get("hw.nx789j_edgeback_enable", -1) >= 0) {
			[pages addObject:@(HKPartAccess)];
		}
		[pages addObject:@(HKPartFreeform)];
		if (sysctlbyname("kern.hakios.jit_apps", NULL, &(size_t){ 0 }, NULL, 0) == 0) {
			[pages addObject:@(HKPartJIT)];
		}
		if (pages.count != 0) {
			[parts addObject:pages];
		}
		NSMutableArray *tools = [NSMutableArray array];
		if (access("/dev/hakios-ir", F_OK) == 0 || access("/hakios/bin/irtool", X_OK) == 0) {
			[tools addObject:@(HKPartIR)];
		}
		[tools addObject:@(HKPartDiag)];
		[parts addObject:tools];
		_parts = parts;
		_zh = chinese();
	}
	return self;
}

- (HKPart)part:(NSIndexPath *)at
{
	return (HKPart)_parts[(NSUInteger)at.section][(NSUInteger)at.row].integerValue;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return (NSInteger)_parts.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	return (NSInteger)_parts[(NSUInteger)section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	return section != 0 ? nil : _zh ? @"手机会重新启动并直接进入澎湃 OS。" : @"Your phone restarts straight into HyperOS.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];     // (a few rows)
	switch ([self part:indexPath]) {
	case HKPartHyperOS:
		cell.textLabel.text = _zh ? @"切换到澎湃 OS" : @"Switch to HyperOS";
		cell.textLabel.textColor = UIColor.systemBlueColor;
		break;
	case HKPartRear:
	case HKPartCamera:
	case HKPartFrontAod:
	case HKPartAccess: {
		HKPart part = [self part:indexPath];
		HKRearPage page = part == HKPartCamera ? HKRearCamera : part == HKPartFrontAod ? HKRearFrontAod : part == HKPartAccess ? HKAccess : HKRearMain;
		cell.textLabel.text = rear_title(page);
		cell.imageView.image = rear_icon(page);
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	}
	case HKPartFreeform:
		cell.textLabel.text = _zh ? @"小窗" : @"Floating Window";
		cell.imageView.image = xiaomi_tool_icon([UIColor colorWithRed:0.18 green:0.54 blue:0.98 alpha:1], @"macwindow.on.rectangle");
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	case HKPartIR:
		cell.textLabel.text = _zh ? @"红外遥控" : @"IR Remote";
		cell.imageView.image = xiaomi_tool_icon([UIColor colorWithRed:0.96 green:0.46 blue:0.16 alpha:1], @"dot.radiowaves.left.and.right");
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	case HKPartDiag:
		cell.textLabel.text = _zh ? @"诊断与日志" : @"Diagnostics & Logs";
		cell.imageView.image = xiaomi_tool_icon([UIColor colorWithRed:0.16 green:0.68 blue:0.48 alpha:1], @"waveform.path.ecg");
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	case HKPartJIT:
		cell.textLabel.text = @"JIT";
		cell.imageView.image = symbol_icon(@"bolt.fill", [UIColor colorWithRed:0.35 green:0.34 blue:0.84 alpha:1]);
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		break;
	}
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	switch ([self part:indexPath]) {
	case HKPartHyperOS:
		[HKTweaksTarget switchToHyperOS:(UIView *)[tableView cellForRowAtIndexPath:indexPath] ?: tableView];
		break;
	case HKPartRear:
		push_ours(self, [[HKRearController alloc] initWithPage:HKRearMain]);
		break;
	case HKPartCamera:
		push_ours(self, [[HKRearController alloc] initWithPage:HKRearCamera]);
		break;
	case HKPartFrontAod:
		push_ours(self, [[HKRearController alloc] initWithPage:HKRearFrontAod]);
		break;
	case HKPartAccess:
		push_ours(self, [[HKRearController alloc] initWithPage:HKAccess]);
		break;
	case HKPartFreeform:
		push_ours(self, [[HKFreeformPrefsController alloc] initWithChinese:_zh]);
		break;
	case HKPartIR:
		push_ours(self, [[HKIRRemoteController alloc] initWithChinese:_zh]);
		break;
	case HKPartDiag:
		push_ours(self, [[HKDiagController alloc] initWithChinese:_zh]);
		break;
	case HKPartJIT:
		push_ours(self, [HKJITController new]);
		break;
	default:
		break;
	}
}
@end


@implementation HKTweaksTarget
+ (void)open:(UIControl *)sender
{
	Class lc = tweaks_class();
	if (lc == Nil) {
		say(@"PSListController missing");
		return;
	}
	UIViewController *host = owner_of(sender);
	UINavigationController *nav = host.navigationController;
	for (UIViewController *p = host; nav == nil && p != nil; p = p.parentViewController) {
		if ([p isKindOfClass:[UINavigationController class]]) {
			nav = (UINavigationController *)p;
		}
	}
	if (nav != nil && (nav.transitionCoordinator != nil || [nav.topViewController isKindOfClass:lc])) {
		return;                                          // a second tap while the first push runs
	}

	UIViewController *list = [[lc alloc] init];
	list.title = @"Tweaks";
	list.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
	use_default_coordinators(list);
	keep_bundle_controllers(list);

	if (nav != nil && hook_stack()) {
		say(@"stack before: %@ (%@, split %@)", stack_text(nav), NSStringFromClass([nav class]),
		    nav.splitViewController == nil ? @"none" : nav.splitViewController.collapsed ? @"collapsed" : @"expanded");
		push_direct(nav, list, YES);
		say(@"stack after: %@", stack_text(nav));
		if ([nav.viewControllers containsObject:list]) {
			__weak UINavigationController *wnav = nav;
			dispatch_async(dispatch_get_main_queue(), ^{       // SwiftUI took it out again at once? then the sheet
				if (wnav != nil && list.parentViewController == nil && ![wnav.viewControllers containsObject:list]) {
					say(@"SwiftUI dropped the Tweaks list: %@", stack_text(wnav));
					[HKTweaksTarget present:list over:host sender:sender];
				}
			});
			dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
				say(@"stack 1.5 s later: %@", stack_text(wnav));
			});
			return;
		}
		say(@"the push was refused");
	}
	[HKTweaksTarget present:list over:host sender:sender];
}

+ (void)openPort:(UIControl *)sender
{
	[UIApplication.sharedApplication openURL:[NSURL URLWithString:PORT_URL] options:@{} completionHandler:nil];
}

+ (void)openXiaomi:(UIControl *)sender
{
	UIViewController *host = owner_of(sender);
	UINavigationController *nav = host.navigationController;
	for (UIViewController *p = host; nav == nil && p != nil; p = p.parentViewController) {
		if ([p isKindOfClass:[UINavigationController class]]) {
			nav = (UINavigationController *)p;
		}
	}
	if (nav != nil && (nav.transitionCoordinator != nil || [nav.topViewController isKindOfClass:[HKXiaomiController class]])) {
		return;
	}
	UIViewController *list = [[HKXiaomiController alloc] init];
	list.title = xiaomi_title();
	list.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
	use_default_coordinators(list);
	if (nav != nil && hook_stack()) {
		push_direct(nav, list, YES);
		if ([nav.viewControllers containsObject:list]) {
			__weak UINavigationController *wnav = nav;
			dispatch_async(dispatch_get_main_queue(), ^{
				if (wnav != nil && list.parentViewController == nil && ![wnav.viewControllers containsObject:list]) {
					say(@"SwiftUI dropped the Xiaomi page");
					[HKTweaksTarget present:list over:host sender:sender];
				}
			});
			return;
		}
	}
	[HKTweaksTarget present:list over:host sender:sender];
}
+ (void)switchToHyperOS:(UIView *)sender
{
	UIViewController *host = owner_of(sender);
	UIViewController *top = host ?: sender.window.rootViewController;
	while (top.presentedViewController != nil) {
		top = top.presentedViewController;
	}
	if (top == nil) {
		return;
	}
	BOOL zh = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
	UIAlertController *ac = [UIAlertController
	    alertControllerWithTitle:zh ? @"切换到澎湃 OS？" : @"Switch to HyperOS?"
	                     message:zh ? @"手机将立即重启并直接进入澎湃 OS。" : @"Your phone will restart now."
	              preferredStyle:UIAlertControllerStyleAlert];
	[ac addAction:[UIAlertAction actionWithTitle:zh ? @"取消" : @"Cancel" style:UIAlertActionStyleCancel handler:nil]];
	[ac addAction:[UIAlertAction actionWithTitle:zh ? @"重新启动" : @"Restart"
	                                       style:UIAlertActionStyleDestructive
	                                     handler:^(UIAlertAction *action) {
		(void)action;
		pid_t pid = 0;
		char *argv[] = { "/hakios/bin/hakios-reboot-hyperos", NULL };
		int rc = posix_spawn(&pid, argv[0], NULL, NULL, argv, environ);
		say(@"switchToHyperOS: spawn %s rc=%d pid=%d", argv[0], rc, (int)pid);
	}]];
	[top presentViewController:ac animated:YES completion:nil];
}

// the fallback (no stack above the root list, SwiftUI's class unknown, push refused or undone): a sheet with a plain stack
+ (void)present:(UIViewController *)list over:(UIViewController *)host sender:(UIView *)sender
{
	if (list.parentViewController != nil) {
		return;                                          // it is in a stack after all
	}
	UINavigationController *n = [[UINavigationController alloc] initWithRootViewController:list];
	list.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
	    initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:[HKTweaksTarget class] action:@selector(close:)];
	UIViewController *top = host ?: sender.window.rootViewController;
	while (top.presentedViewController != nil) {
		top = top.presentedViewController;
	}
	modal_nav = n;
	[top presentViewController:n animated:YES completion:nil];
	say(@"Tweaks list presented modally over %@", NSStringFromClass([top class]));
}

+ (void)close:(id)sender
{
	UINavigationController *n = modal_nav;
	if (n.presentingViewController != nil && n.presentedViewController == nil && n.transitionCoordinator == nil) {
		[n.presentingViewController dismissViewControllerAnimated:YES completion:nil];
	}
}
@end

static UIImage *
icon_sized(UIImage *img)
{
	CGSize sz = CGSizeMake(ICON_PT, ICON_PT);
	return [[[[UIGraphicsImageRenderer alloc] initWithSize:sz] imageWithActions:^(UIGraphicsImageRendererContext *c) {
		[img drawInRect:CGRectMake(0, 0, sz.width, sz.height)];
	}] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIImage *
port_icon(void)
{
	UIImage *img = [UIImage imageWithContentsOfFile:PORT_ICON];
	return img != nil ? icon_sized(img) : [UIImage systemImageNamed:@"link"];
}

static UIImage *
row_icon(void)
{
	static UIImage *icon;
	static dispatch_once_t once;
	dispatch_once(&once, ^{
		UIImage *img = [UIImage imageWithContentsOfFile:ICON_FILE];
		NSString *from = @"built in";
		if (img == nil) {
			NSBundle *b = [NSBundle bundleWithPath:SHUFFLE_BUNDLE];
			img = b != nil ? [UIImage imageNamed:@"tweak" inBundle:b compatibleWithTraitCollection:nil] : nil;
			from = @"shuffle.bundle";
		}
		if (img != nil) {
			icon = icon_sized(img);
			say(@"row icon: Shuffle's Tweaks icon (%@, %.0fx%.0f, scale %.0f)", from, img.size.width,
			    img.size.height, img.scale);
		} else {
			icon = [UIImage systemImageNamed:@"wrench.and.screwdriver.fill"];
			say(@"row icon: %@ and %@/tweak.png missing -- SF symbol used", ICON_FILE, SHUFFLE_BUNDLE);
		}
	});
	return icon;
}

// the arrow of Apple's rows (no SF Symbol at any size or weight is the same)
static UIImage *
chevron(void)
{
	UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(8, 13)]
	    imageWithActions:^(UIGraphicsImageRendererContext *c) {
		UIBezierPath *p = [UIBezierPath bezierPath];
		[p moveToPoint:CGPointMake(1.5, 1.5)];
		[p addLineToPoint:CGPointMake(6.5, 6.5)];
		[p addLineToPoint:CGPointMake(1.5, 11.5)];
		p.lineWidth = 1.875;
		p.lineCapStyle = kCGLineCapRound;
		p.lineJoinStyle = kCGLineJoinRound;
		[p stroke];
	}];
	return [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate].imageFlippedForRightToLeftLayoutDirection;
}

static UIButton *
make_row(NSString *title, UIImage *icon, SEL action)
{
	UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
	UIButtonConfiguration *c = [UIButtonConfiguration grayButtonConfiguration];
	c.title = title;
	c.image = icon;
	c.imagePadding = TITLE_X - ICON_X - ICON_PT;
	c.baseForegroundColor = UIColor.labelColor;
	c.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *in) {
		NSMutableDictionary *o = [in mutableCopy];
		o[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
		return o;
	};
	c.background.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
	c.background.cornerRadius = 0;                               // (the card has the corners)
	c.cornerStyle = UIButtonConfigurationCornerStyleFixed;
	c.contentInsets = NSDirectionalEdgeInsetsMake(10, ICON_X, 10, 40);
	b.configuration = c;
	b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
	b.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;       // (the titles stay black behind an alert)
	UIImageView *chev = [[UIImageView alloc] initWithImage:chevron()];
	chev.tintColor = UIColor.tertiaryLabelColor;
	chev.userInteractionEnabled = NO;
	chev.tag = CHEVRON_TAG;
	[b addSubview:chev];
	[b addTarget:[HKTweaksTarget class] action:action forControlEvents:UIControlEventTouchUpInside];
	return b;
}

static UIImage *
hyperos_icon(void)
{
	UIImage *img = [UIImage imageWithContentsOfFile:HYPEROS_ICON];
	if (img != nil) {
		return icon_sized(img);
	}
	UIImage *base = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
	if (base == nil) {
		base = [UIImage systemImageNamed:@"power"];
	}
	return [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(ICON_PT, ICON_PT)]
	    imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
		(void)ctx;
		[[UIColor systemBlueColor] setFill];
		[[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, ICON_PT, ICON_PT) cornerRadius:6.5] fill];
		if (base != nil) {
			UIImage *white = [base imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
			CGFloat pad = 5.0;
			[white drawInRect:CGRectMake(pad, pad, ICON_PT - pad * 2, ICON_PT - pad * 2)];
		}
	}];
}

// started without tweaks (boot-arg notweaks=1)? Their switches would do nothing then: no row for them
static BOOL
tweaks_off(void)
{
	char args[1024] = " ";
	size_t size = sizeof(args) - 2;

	return sysctlbyname("kern.bootargs", args + 1, &size, NULL, 0) == 0 && strstr(args, " notweaks=1") != NULL;
}

// one section of the list, as Apple's: rounded, its rows below each other with lines between them
@interface HKRowsCard : UIView
@property (nonatomic, strong) NSArray<UIButton *> *rows;
@property (nonatomic, strong) NSArray<UIView *> *lines;
@end

@implementation HKRowsCard
- (void)layoutSubviews
{
	[super layoutSubviews];
	BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
	CGFloat w = self.bounds.size.width, h = self.bounds.size.height / self.rows.count, y = 0;
	for (UIButton *row in self.rows) {
		UIView *chev = [row viewWithTag:CHEVRON_TAG];
		CGSize cs = chev.intrinsicContentSize;
		row.frame = CGRectMake(0, y, w, h);
		chev.frame = CGRectMake(rtl ? CHEVRON_END - cs.width : w - CHEVRON_END, (h - cs.height) / 2, cs.width, cs.height);
		y += h;
	}
	for (NSUInteger i = 0; i < self.lines.count; i++) {
		self.lines[i].frame = CGRectMake(rtl ? LINE_END : TITLE_X, h * (CGFloat)(i + 1) - 1, w - TITLE_X - LINE_END, 1);
	}
}
@end

static HKRowsCard *
make_card(void)
{
	HKRowsCard *card = [HKRowsCard new];
	card.tag = CARD_TAG;
	card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
	card.layer.cornerRadius = ROW_RADIUS;
	card.layer.cornerCurve = @"continuous";                      // (kCACornerCurveContinuous, without QuartzCore)
	card.clipsToBounds = YES;
	NSMutableArray<UIButton *> *rows = [NSMutableArray array];
	if (!tweaks_off()) {
		[rows addObject:make_row(@"Tweaks", row_icon(), @selector(open:))];
	}
	[rows addObject:make_row(xiaomi_title(), hyperos_icon(), @selector(openXiaomi:))];
	[rows addObject:make_row(@"GitHub", port_icon(), @selector(openPort:))];
	card.rows = rows;
	for (UIButton *row in card.rows) {
		[card addSubview:row];
	}
	NSMutableArray<UIView *> *lines = [NSMutableArray array];
	for (NSUInteger i = 1; i < card.rows.count; i++) {
		UIView *ln = [UIView new];
		ln.backgroundColor = UIColor.separatorColor;
		ln.userInteractionEnabled = NO;
		[card addSubview:ln];
		[lines addObject:ln];
	}
	card.lines = lines;
	return card;
}

// Settings' root list? Answer kept per view once it has a host (the host is its superview = nextResponder).
static char kSidebarKey, kInsetKey, kBottomKey;
static BOOL
is_sidebar(UICollectionView *cv)
{
	NSNumber *known = objc_getAssociatedObject(cv, &kSidebarKey);
	if (known != nil) {
		return known.boolValue;
	}
	if ([cv.accessibilityIdentifier isEqualToString:SIDEBAR]) {
		objc_setAssociatedObject(cv, &kSidebarKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		return YES;
	}
	UIView *host = cv.superview;
	if (host == nil) {
		return NO;                                       // not decided yet: asked again on the next layout
	}
	UIResponder *next = cv.nextResponder;                // the one the logs showed (same view as the superview here)
	BOOL yes = strstr(class_getName([host class]), SIDEBAR_HOST) != NULL ||
	           (next != nil && strstr(class_getName([next class]), SIDEBAR_HOST) != NULL);
	objc_setAssociatedObject(cv, &kSidebarKey, @(yes), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return yes;
}

// Apple's rows in this very list, from its layout: where the last one ends, how wide and high it is, and the smallest space
// between two sections (one with a text under it is further from the next)
struct rows_look {
	CGFloat x, width, height, end, gap;
};

static BOOL
rows_look(UICollectionView *cv, struct rows_look *l)
{
	CGFloat before = 0;
	BOOL any = NO;

	*l = (struct rows_look){ 0 };
	for (NSInteger s = 0; s < cv.numberOfSections; s++) {
		NSInteger n = [cv numberOfItemsInSection:s];
		if (n == 0) {
			continue;
		}
		CGRect first = [cv layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:s]].frame;
		CGRect last = [cv layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:n - 1 inSection:s]].frame;
		if (last.size.width < 1 || last.size.height < 1) {
			continue;
		}
		CGFloat gap = first.origin.y - before;
		if (any && gap >= 4 && (l->gap == 0 || gap < l->gap)) {
			l->gap = gap;
		}
		before = CGRectGetMaxY(last);
		any = YES;
		l->x = last.origin.x;
		l->width = last.size.width;
		l->height = last.size.height;
		l->end = before;
	}
	return any && l->x >= 4 && l->gap <= 60 && l->height >= 36 && l->height <= 100 && l->width >= cv.bounds.size.width / 2;
}

// the rows under the last section; idempotent (runs from UIKit's and from SwiftUI's own layoutSubviews)
static void
place_rows(UICollectionView *self)
{
	if (!is_sidebar(self)) {
		return;
	}
	HKRowsCard *card = [self viewWithTag:CARD_TAG];
	if (card == nil) {
		card = make_card();
		[self addSubview:card];
		say(@"sidebar collection view found: %@ in %@; Tweaks and GitHub added", NSStringFromClass([self class]),
		    NSStringFromClass([self.superview class]));
	}
	struct rows_look l;
	BOOL read = rows_look(self, &l);
	if (!read) {                                             // the list is not there yet, or not as it was
		UIEdgeInsets m = self.layoutMargins;
		l = (struct rows_look){ .x = m.left, .width = self.bounds.size.width - m.left - m.right, .height = 52,
		    .end = self.contentSize.height };
	}
	if (l.gap == 0) {
		l.gap = 20;
	}
	static CGFloat said;
	if (read && said != l.x + l.gap * 1000) {
		said = l.x + l.gap * 1000;
		say(@"rows: x %.1f, width %.1f of %.1f, height %.1f, %.1f apart, last ends at %.1f of %.1f", l.x, l.width,
		    self.bounds.size.width, l.height, l.gap, l.end, self.contentSize.height);
	}

	CGRect f = CGRectMake(l.x, l.end + l.gap, l.width, l.height * card.rows.count);
	if (!CGRectEqualToRect(card.frame, f)) {
		card.frame = f;
	}

	NSNumber *bottom = objc_getAssociatedObject(self, &kBottomKey);       // the list's own, before ours
	UIEdgeInsets in = self.contentInset;
	if (bottom == nil) {
		bottom = @(in.bottom);
		objc_setAssociatedObject(self, &kBottomKey, bottom, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	}
	CGFloat need = ceil(CGRectGetMaxY(f) + l.gap - self.contentSize.height) + bottom.doubleValue;
	if (read && in.bottom < need) {                          // room for the rows (SwiftUI may reset it)
		NSUInteger tries = [objc_getAssociatedObject(self, &kInsetKey) unsignedIntegerValue];
		if (tries < INSET_TRIES) {                       // never fight SwiftUI in a loop (watchdog)
			objc_setAssociatedObject(self, &kInsetKey, @(tries + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
			in.bottom = need;
			self.contentInset = in;
			if (tries + 1 == INSET_TRIES) {
				say(@"contentInset set %u times: left alone now", INSET_TRIES);
			}
		}
	}
	[self bringSubviewToFront:card];
}

static IMP orig_layout;
static void
my_layout(UICollectionView *self, SEL _cmd)
{
	((void (*)(id, SEL))orig_layout)(self, _cmd);
	place_rows(self);
}

// SwiftUI.UpdateCoalescingCollectionView overrides layoutSubviews (class-dump of iOS 27's SwiftUI): hooked too, so the row
// is placed even if that override does not reach -[UICollectionView layoutSubviews]
#define SUI_CV "_TtC7SwiftUI30UpdateCoalescingCollectionView"
static IMP orig_layout_sui;
static void
my_layout_sui(UICollectionView *self, SEL _cmd)
{
	((void (*)(id, SEL))orig_layout_sui)(self, _cmd);
	place_rows(self);
}

// first runs: log every collection view's identifier once, in case SwiftUI does not hand the id to UIKit
static IMP orig_move;
static void
my_move(UICollectionView *self, SEL _cmd)
{
	((void (*)(id, SEL))orig_move)(self, _cmd);
	static int logged;
	if (self.window != nil && logged < 4) {                  // a few only: say() stops after 80 lines per process
		logged++;
		say(@"collection view %@ id '%@' in %@", NSStringFromClass([self class]), self.accessibilityIdentifier,
		    NSStringFromClass([self.nextResponder class]));
	}
}

/*
 * Settings stability guards (ported from chashaochang/nx789j):
 *  1. NSURL nil-path guard: prevents General -> iPhone Storage SIGABRT when
 *     sandbox_container_path_for_pid() returns nil into +[NSURL fileURLWithPath:nil ...].
 *  2. CRCarKitServiceClient sync XPC short-circuit: prevents Notifications / CarPlay
 *     main-thread hangs when com.apple.carkit.service is not running (yields immediately
 *     when carkitd is live).
 */
#define PREFS_FALLBACK_DIR "/tmp/hakios-prefs-fallback"

static IMP orig_url_cls_with_dir, orig_url_cls_no_dir, orig_url_init_with_dir, orig_url_init_no_dir;
static IMP orig_carkit_perform_sync, orig_carkit_sync_fetch, orig_carkit_fetch;

static NSString *
guard_nil_url_path(NSString *path)
{
	if (path != nil) {
		return path;
	}
	mkdir(PREFS_FALLBACK_DIR, 0755);
	static unsigned logged;
	if (logged++ < 3) {
		say(@"guarded nil NSURL file path -> %s", PREFS_FALLBACK_DIR);
	}
	return @PREFS_FALLBACK_DIR;
}

static id
my_url_cls_with_dir(id self, SEL _cmd, NSString *path, BOOL is_dir)
{
	return ((id (*)(id, SEL, id, BOOL))orig_url_cls_with_dir)(self, _cmd, guard_nil_url_path(path), is_dir);
}

static id
my_url_cls_no_dir(id self, SEL _cmd, NSString *path)
{
	return ((id (*)(id, SEL, id))orig_url_cls_no_dir)(self, _cmd, guard_nil_url_path(path));
}

static id
my_url_init_with_dir(id self, SEL _cmd, NSString *path, BOOL is_dir)
{
	return ((id (*)(id, SEL, id, BOOL))orig_url_init_with_dir)(self, _cmd, guard_nil_url_path(path), is_dir);
}

static id
my_url_init_no_dir(id self, SEL _cmd, NSString *path)
{
	return ((id (*)(id, SEL, id))orig_url_init_no_dir)(self, _cmd, guard_nil_url_path(path));
}

static BOOL
carkit_service_live(void)
{
	mach_port_t port = MACH_PORT_NULL;
	kern_return_t kr = bootstrap_look_up(bootstrap_port, "com.apple.carkit.service", &port);
	if (kr == KERN_SUCCESS && port != MACH_PORT_NULL) {
		mach_port_deallocate(mach_task_self(), port);
		return YES;
	}
	return NO;
}

static void
my_carkit_perform_sync(id self, SEL _cmd, id service_block, id error_handler)
{
	if (carkit_service_live() && orig_carkit_perform_sync != NULL) {
		((void (*)(id, SEL, id, id))orig_carkit_perform_sync)(self, _cmd, service_block, error_handler);
		return;
	}
	static unsigned logged;
	if (logged++ < 3) {
		say(@"CRCarKitServiceClient sync XPC -> fail-fast (carkitd absent)");
	}
	if (error_handler != nil) {
		void (^eh)(NSError *) = (void (^)(NSError *))error_handler;
		eh([NSError errorWithDomain:NSCocoaErrorDomain code:4099 userInfo:nil]);
	}
}

static void
my_carkit_fetch(id self, SEL _cmd, id completion)
{
	if (carkit_service_live() && orig_carkit_fetch != NULL) {
		((void (*)(id, SEL, id))orig_carkit_fetch)(self, _cmd, completion);
		return;
	}
	if (completion != nil) {
		void (^cb)(NSSet *, NSError *) = (void (^)(NSSet *, NSError *))completion;
		cb([NSSet set], nil);
	}
}

static void
my_carkit_sync_fetch(id self, SEL _cmd, id completion)
{
	if (carkit_service_live() && orig_carkit_sync_fetch != NULL) {
		((void (*)(id, SEL, id))orig_carkit_sync_fetch)(self, _cmd, completion);
		return;
	}
	if (completion != nil) {
		void (^cb)(NSSet *, NSError *) = (void (^)(NSSet *, NSError *))completion;
		cb([NSSet set], nil);
	}
}

static BOOL
replace_cls_method(Class cls, SEL sel, IMP imp, IMP *orig_out)
{
	Method m = cls != Nil ? class_getClassMethod(cls, sel) : NULL;
	if (m == NULL) {
		return NO;
	}
	*orig_out = method_setImplementation(m, imp);
	return *orig_out != NULL;
}

static void
install_settings_stability_guards(void)
{
	Class url_cls = [NSURL class];
	int url_ok = 0;
	url_ok += replace_cls_method(url_cls, @selector(fileURLWithPath:isDirectory:), (IMP)my_url_cls_with_dir, &orig_url_cls_with_dir) ? 1 : 0;
	url_ok += replace_cls_method(url_cls, @selector(fileURLWithPath:), (IMP)my_url_cls_no_dir, &orig_url_cls_no_dir) ? 1 : 0;
	url_ok += replace(url_cls, @selector(initFileURLWithPath:isDirectory:), (IMP)my_url_init_with_dir, &orig_url_init_with_dir) ? 1 : 0;
	url_ok += replace(url_cls, @selector(initFileURLWithPath:), (IMP)my_url_init_no_dir, &orig_url_init_no_dir) ? 1 : 0;

	Class ck_client = objc_getClass("CRCarKitServiceClient");
	Class ck_mgr = objc_getClass("CRPairedVehicleManager");
	BOOL ck_ok = ck_client != Nil && replace(ck_client, @selector(performSynchronousServiceBlock:errorHandler:), (IMP)my_carkit_perform_sync, &orig_carkit_perform_sync);
	if (ck_mgr != Nil) {
		(void)replace(ck_mgr, @selector(fetchAllVehiclesWithCompletion:), (IMP)my_carkit_fetch, &orig_carkit_fetch);
		(void)replace(ck_mgr, @selector(synchronousFetchAllVehiclesWithCompletion:), (IMP)my_carkit_sync_fetch, &orig_carkit_sync_fetch);
	}
	say(@"stability guards: NSURL nil-path (%d/4), CRCarKitServiceClient (%s)", url_ok, ck_ok ? "hooked" : "absent");
}

/* Settings bottom search diagnostic + local 1071-item cache & Chinese/English/Pinyin fallback. */
static IMP orig_csq_start, orig_cuq_start, orig_csq_handle, orig_cuq_init, orig_csi_index, orig_sc_set_active, orig_sb_set_text, orig_tf_insert;
static int g_search_trace_n;
static int g_sample_items_logged;
static NSMutableDictionary<NSString *, id> *g_cached_search_items;
static NSMutableDictionary<NSString *, NSString *> *g_cached_search_text;
static NSMutableDictionary<NSString *, NSString *> *g_cached_search_pinyin;
static id g_search_cache_lock;

static NSUInteger
search_cache_count(void)
{
	if (g_search_cache_lock == nil) {
		return 0;
	}
	@synchronized(g_search_cache_lock) {
		return g_cached_search_items.count;
	}
}

static void
search_log_file(const char *c)
{
	if (c == NULL) {
		return;
	}
	/* r87: one fd kept for the trace file (was open+write+close per line) */
	static int lfd = -1;
	if (lfd < 0) {
		int fd = open("/private/var/tmp/search_trace.log", O_WRONLY | O_CREAT | O_APPEND | O_NOCTTY, 0644);
		if (fd >= 0) {
			lfd = fd;
		}
	}
	if (lfd >= 0) {
		(void)write(lfd, c, strlen(c));
	}
}

static void
search_say(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void
search_say(NSString *fmt, ...)
{
	int n = __atomic_fetch_add(&g_search_trace_n, 1, __ATOMIC_RELAXED);
	if (n >= 200) {
		return;
	}
	va_list ap;
	va_start(ap, fmt);
	NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
	va_end(ap);
	NSString *line = [NSString stringWithFormat:@"hakios-search: Preferences[%d]: %@\n", getpid(), s];
	const char *c = line.UTF8String;
	search_log_file(c);
	if (n < 36 && c != NULL) {
		/* r87: one console fd kept for the process (was open+write+close per line) */
		static int console = -1;
		if (console < 0) {
			int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
			if (fd >= 0) {
				console = fd;
			}
		}
		if (console >= 0) {
			(void)write(console, c, strlen(c));
		}
	}
}

static NSString *
search_item_str(id obj, const char *sel_name)
{
	SEL sel = sel_registerName(sel_name);
	if (obj == nil || ![obj respondsToSelector:sel]) {
		return nil;
	}
	id v = ((id (*)(id, SEL))objc_msgSend)(obj, sel);
	return [v isKindOfClass:[NSString class]] ? (NSString *)v : nil;
}

static NSString *
search_strip_spaces(NSString *src)
{
	if (src.length == 0) {
		return @"";
	}
	NSMutableString *m = [NSMutableString stringWithCapacity:src.length];
	for (NSUInteger i = 0; i < src.length; i++) {
		unichar ch = [src characterAtIndex:i];
		if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' ||
		    ch == 0x2006 || ch == 0x00A0 || ch == '-' || ch == '_') {
			continue;
		}
		[m appendFormat:@"%C", ch];
	}
	return m.lowercaseString ?: @"";
}

static NSString *
search_to_pinyin(NSString *src)
{
	if (src.length == 0) {
		return @"";
	}
	NSMutableString *m = [src mutableCopy];
	CFStringTransform((__bridge CFMutableStringRef)m, NULL, kCFStringTransformToLatin, false);
	CFStringTransform((__bridge CFMutableStringRef)m, NULL, kCFStringTransformStripDiacritics, false);
	return search_strip_spaces(m);
}

/* Built-in structured entries for instant matching + URL mapping (also supplements Spotlight items). */
typedef struct {
	const char *title_zh;
	const char *title_en;
	const char *desc_zh;
	const char *keywords;
	const char *url;
} HKQuickSettingEntry;

static const HKQuickSettingEntry kQuickSettings[] = {
	{ "无线局域网", "Wi-Fi", "网络", "wifi,wlan,wl,无线,网络,无线网", "prefs:root=WIFI" },
	{ "蓝牙", "Bluetooth", "设备连接", "bt,bluetooth,lanya,蓝牙,耳机,音箱", "prefs:root=Bluetooth" },
	{ "蜂窝网络", "Cellular", "网络", "cellular,mobile,sim,5g,4g,流量,蜂窝,电话卡", "prefs:root=MOBILE_DATA_SETTINGS_ID" },
	{ "个人热点", "Personal Hotspot", "网络", "hotspot,tether,ap,热点,个人热点,共享网络", "prefs:root=INTERNET_TETHERING" },
	{ "飞行模式", "Airplane Mode", "网络", "airplane,flight,飞行,飞机,飞行模式", "prefs:root=AIRPLANE_MODE" },
	{ "VPN", "VPN", "通用→VPN与设备管理", "vpn,proxy,代理", "prefs:root=General&path=ManagedConfigurationList/VPN" },
	{ "通知", "Notifications", "提醒", "notifications,alert,通知,消息,推送,角标", "prefs:root=NOTIFICATIONS_ID" },
	{ "声音与触感", "Sounds & Haptics", "音频与振动", "sound,haptic,ringtone,volume,声音,触感,铃声,振动,震动", "prefs:root=Sounds" },
	{ "专注模式", "Focus", "勿扰", "focus,dnd,勿扰,专注,睡眠", "prefs:root=DO_NOT_DISTURB" },
	{ "屏幕使用时间", "Screen Time", "统计与限制", "screentime,屏幕时间,屏幕使用时间", "prefs:root=SCREEN_TIME" },
	{ "通用", "General", "系统", "general,tongyong,通用", "prefs:root=General" },
	{ "关于本机", "About", "通用→关于本机", "about,version,serial,关于,关于本机,版本,序列号,型号", "prefs:root=General&path=About" },
	{ "软件更新", "Software Update", "通用→软件更新", "update,ios,ota,更新,软件更新,升级", "prefs:root=General&path=SOFTWARE_UPDATE_LINK" },
	{ "隔空投送", "AirDrop", "通用→隔空投送", "airdrop,awdl,隔空,隔空投送,投送", "prefs:root=General&path=AIRDROP_LINK" },
	{ "车载", "CarPlay", "通用→CarPlay车载", "carplay,car,车载,汽车,投屏", "prefs:root=General&path=CARPLAY" },
	{ "iPhone储存空间", "iPhone Storage", "通用→储存空间", "storage,space,储存,存储,空间,容量", "prefs:root=General&path=STORAGE_MGMT" },
	{ "键盘", "Keyboard", "通用→键盘", "keyboard,ime,input,键盘,输入法,拼音", "prefs:root=General&path=Keyboard" },
	{ "语言与地区", "Language & Region", "通用→语言与地区", "language,region,locale,语言,地区,中文,英文", "prefs:root=General&path=INTERNATIONAL" },
	{ "日期与时间", "Date & Time", "通用→日期与时间", "date,time,timezone,日期,时间,时区", "prefs:root=General&path=DATE_AND_TIME" },
	{ "VPN与设备管理", "VPN & Device Management", "通用→VPN与设备管理", "profile,mdm,cert,描述文件,证书,设备管理", "prefs:root=General&path=ManagedConfigurationList" },
	{ "控制中心", "Control Center", "显示与操作", "control,控制中心", "prefs:root=ControlCenter" },
	{ "显示与亮度", "Display & Brightness", "显示与操作", "display,brightness,dark,font,显示,亮度,深色模式,暗黑,文字大小,熄屏,息屏", "prefs:root=DISPLAY" },
	{ "墙纸", "Wallpaper", "外观", "wallpaper,锁屏,桌面,墙纸,壁纸", "prefs:root=Wallpaper" },
	{ "辅助功能", "Accessibility", "显示与操作", "accessibility,voiceover,touch,zoom,辅助功能,无障碍,旁白,触控,缩放", "prefs:root=ACCESSIBILITY" },
	{ "搜索", "Search", "Siri与搜索", "search,spotlight,搜索,聚焦", "prefs:root=SIRI" },
	{ "电池", "Battery", "电源", "battery,charging,power,电池,电量,充电,低电量,健康", "prefs:root=BATTERY_USAGE" },
	{ "隐私与安全性", "Privacy & Security", "安全", "privacy,security,location,camera,mic,隐私,安全,定位,相机,麦克风,权限", "prefs:root=Privacy" },
	{ "定位服务", "Location Services", "隐私与安全性→定位服务", "location,gps,定位,位置,地图", "prefs:root=Privacy&path=LOCATION" },
	{ "相机", "Camera", "App→相机", "camera,photo,video,相机,拍照,录像,长焦", "prefs:root=CAMERA" },
	{ "照片", "Photos", "App→照片", "photos,gallery,照片,相册,图库", "prefs:root=Photos" },
	{ "Safari浏览器", "Safari", "App→Safari浏览器", "safari,browser,浏览器,网页", "prefs:root=SAFARI" },
	{ "电话", "Phone", "App→电话", "phone,call,电话,通话,来电", "prefs:root=Phone" },
	{ "信息", "Messages", "App→信息", "messages,sms,imessage,信息,短信", "prefs:root=MESSAGES" },
	{ "App", "Apps", "已安装的App", "apps,application,应用,软件,程序", "prefs:root=APPS" },
	{ "开发者", "Developer", "调试", "developer,debug,开发者,调试", "prefs:root=DEVELOPER" },
	{ "App Store", "App Store", "App→App Store", "appstore,store,商店,下载,应用商店", "prefs:root=STORE" },
	{ "密码", "Passwords", "安全", "password,passkey,密码,钥匙串", "prefs:root=PASSWORDS" },
	{ "面容ID与密码", "Face ID & Passcode", "安全", "faceid,passcode,fingerprint,密码,锁屏密码,指纹,面容", "prefs:root=PASSCODE" },
	{ "Apple账户", "Apple Account", "顶部账户", "icloud,account,appleid,账户,账号,云盘,icloud", "prefs:root=APPLE_ACCOUNT" },
};

static NSString *
search_url_for_entry(NSString *uid, NSString *dom, NSString *title, NSString *desc, NSString *explicitUrl)
{
	if (explicitUrl.length > 0) {
		return explicitUrl;
	}
	NSString *d = dom ?: @"";
	NSString *u = uid ?: @"";
	NSString *dc = desc ?: @"";
	NSString *tt = title ?: @"";
	NSString *all = [NSString stringWithFormat:@"%@ %@ %@ %@", d, u, dc, tt];

	// Installed app settings pages
	if ([d containsString:@"OpenInstalledAppsSettingsDeepLinks"]) {
		NSString *prefix = @"OpenInstalledAppsSettingsDeepLinks.InstalledAppsSettingsDeepLinks.";
		if ([u hasPrefix:prefix]) {
			NSString *bid = [u substringFromIndex:prefix.length];
			if ([bid isEqualToString:@"root"]) {
				return @"prefs:root=APPS";
			}
			if (bid.length > 0) {
				return [NSString stringWithFormat:@"prefs:root=%@", bid];
			}
		}
	}
	// Smart mapping from iOS 27 deep-link domain / Chinese breadcrumb
	if ([all containsString:@"AIRDROP"] || [all containsString:@"AirDrop"] || [all containsString:@"隔空投送"])
		return @"prefs:root=General&path=AIRDROP_LINK";
	if ([all containsString:@"CARPLAY"] || [all containsString:@"CarPlay"] || [all containsString:@"车载"])
		return @"prefs:root=General&path=CARPLAY";
	if ([all containsString:@"KEYBOARDS"] || [all containsString:@"Keyboard"] || [dc hasPrefix:@"通用→键盘"])
		return @"prefs:root=General&path=Keyboard";
	if ([all containsString:@"LegalAndRegulatory"] || [dc containsString:@"法律与监管"])
		return @"prefs:root=General&path=About/LEGAL_AND_REGULATORY";
	if ([dc containsString:@"通用→关于本机"] || [all containsString:@"AboutSettings"])
		return @"prefs:root=General&path=About";
	if ([dc containsString:@"通用→软件更新"] || [all containsString:@"SoftwareUpdate"])
		return @"prefs:root=General&path=SOFTWARE_UPDATE_LINK";
	if ([dc containsString:@"通用→语言与地区"])
		return @"prefs:root=General&path=INTERNATIONAL";
	if ([dc containsString:@"通用→日期与时间"])
		return @"prefs:root=General&path=DATE_AND_TIME";
	if ([dc containsString:@"通用→储存空间"] || [all containsString:@"Storage"])
		return @"prefs:root=General&path=STORAGE_MGMT";
	if ([dc hasPrefix:@"通用"])
		return @"prefs:root=General";
	if ([all containsString:@"NetworkDetails"] || [dc hasPrefix:@"Wi-Fi"] || [dc hasPrefix:@"无线局域网"])
		return @"prefs:root=WIFI";
	if ([dc hasPrefix:@"蓝牙"] || [all containsString:@"BluetoothSettings"])
		return @"prefs:root=Bluetooth";
	if ([dc hasPrefix:@"蜂窝网络"] || [all containsString:@"Cellular"])
		return @"prefs:root=MOBILE_DATA_SETTINGS_ID";
	if ([dc containsString:@"个人热点"] || [all containsString:@"Hotspot"])
		return @"prefs:root=INTERNET_TETHERING";
	if ([dc hasPrefix:@"无障碍"] || [dc hasPrefix:@"辅助功能"] || [all containsString:@"Accessibility"])
		return @"prefs:root=ACCESSIBILITY";
	if ([dc hasPrefix:@"隐私与安全性"] || [all containsString:@"Privacy"])
		return @"prefs:root=Privacy";
	if ([dc hasPrefix:@"显示与亮度"] || [all containsString:@"Display"])
		return @"prefs:root=DISPLAY";
	if ([dc hasPrefix:@"声音与触感"] || [all containsString:@"Sounds"])
		return @"prefs:root=Sounds";
	if ([dc hasPrefix:@"通知"] || [all containsString:@"Notification"])
		return @"prefs:root=NOTIFICATIONS_ID";
	if ([dc hasPrefix:@"专注模式"] || [all containsString:@"Focus"])
		return @"prefs:root=DO_NOT_DISTURB";
	if ([dc hasPrefix:@"电池"] || [all containsString:@"Battery"])
		return @"prefs:root=BATTERY_USAGE";
	if ([dc hasPrefix:@"墙纸"] || [all containsString:@"Wallpaper"])
		return @"prefs:root=Wallpaper";
	if ([dc hasPrefix:@"控制中心"] || [all containsString:@"ControlCenter"])
		return @"prefs:root=ControlCenter";
	if ([dc hasPrefix:@"相机"] || [all containsString:@"Camera"])
		return @"prefs:root=CAMERA";
	if ([dc hasPrefix:@"照片"] || [all containsString:@"Photos"])
		return @"prefs:root=Photos";
	if ([dc hasPrefix:@"Safari"] || [all containsString:@"Safari"])
		return @"prefs:root=SAFARI";
	if ([dc hasPrefix:@"Siri"] || [dc hasPrefix:@"搜索"] || [all containsString:@"Siri"])
		return @"prefs:root=SIRI";
	if ([dc hasPrefix:@"屏幕使用时间"])
		return @"prefs:root=SCREEN_TIME";
	if ([dc hasPrefix:@"信息"] || [all containsString:@"Messages"])
		return @"prefs:root=MESSAGES";
	if ([dc hasPrefix:@"电话"] || [all containsString:@"Phone"])
		return @"prefs:root=Phone";
	if ([dc hasPrefix:@"TV"])
		return @"prefs:root=TVAPP";
	if ([dc hasPrefix:@"音乐"] || [all containsString:@"Music"])
		return @"prefs:root=MUSIC";
	if ([dc hasPrefix:@"App Store"] || [all containsString:@"AppStore"])
		return @"prefs:root=STORE";
	return @"";
}

static NSMutableArray<NSDictionary *> *g_cached_entries;

static void
cache_and_log_search_items(NSArray *items, BOOL log_samples)
{
	if (![items isKindOfClass:[NSArray class]] || items.count == 0) {
		return;
	}
	@synchronized(g_search_cache_lock) {
		if (g_cached_entries == nil) {
			g_cached_entries = [NSMutableArray array];
		}
		for (id item in items) {
			NSString *uid = search_item_str(item, "uniqueIdentifier");
			if (uid.length == 0 || g_cached_search_items[uid] != nil || g_cached_search_items.count >= 4096) {
				continue;
			}
			NSString *dom = search_item_str(item, "domainIdentifier") ?: @"";
			id attrs = [item respondsToSelector:sel_registerName("attributeSet")]
			    ? ((id (*)(id, SEL))objc_msgSend)(item, sel_registerName("attributeSet")) : nil;
			NSString *title = search_item_str(attrs, "title") ?: search_item_str(attrs, "displayName") ?: @"";
			if (title.length == 0) {
				continue;
			}
			NSString *desc = search_item_str(attrs, "contentDescription") ?: @"";
			id kw = (attrs && [attrs respondsToSelector:sel_registerName("keywords")])
			    ? ((id (*)(id, SEL))objc_msgSend)(attrs, sel_registerName("keywords")) : nil;
			NSString *kwStr = [kw isKindOfClass:[NSArray class]] ? [((NSArray *)kw) componentsJoinedByString:@","] : @"";
			NSString *combined = search_strip_spaces([NSString stringWithFormat:@"%@ %@ %@ %@", title, desc, kwStr, uid]);
			NSString *py = search_to_pinyin([NSString stringWithFormat:@"%@ %@ %@", title, desc, kwStr]);
			g_cached_search_items[uid] = item;
			g_cached_search_text[uid] = combined;
			g_cached_search_pinyin[uid] = py;
			[g_cached_entries addObject:@{
				@"uid": uid,
				@"dom": dom,
				@"title": title,
				@"desc": desc,
				@"url": search_url_for_entry(uid, dom, title, desc, nil),
				@"txt": combined,
				@"py": py,
			}];
			if (log_samples) {
				int idx = __atomic_fetch_add(&g_sample_items_logged, 1, __ATOMIC_RELAXED);
				if (idx < 6) {
					NSString *kwShort = kwStr.length > 60 ? [kwStr substringToIndex:60] : kwStr;
					search_say(@"item[%d] uid='%@' title='%@' desc='%@' kw='%@'",
					    idx, uid, title, desc.length > 30 ? [desc substringToIndex:30] : desc, kwShort);
				}
			}
		}
	}
}

static NSArray<NSDictionary *> *
local_search_entries(NSString *raw_query)
{
	NSString *q = search_strip_spaces(raw_query ?: @"");
	if (q.length == 0) {
		return @[];
	}
	NSString *qpy = search_to_pinyin(raw_query ?: @"");
	NSMutableArray<NSDictionary *> *top = [NSMutableArray array];
	NSMutableArray<NSDictionary *> *rest = [NSMutableArray array];
	NSMutableSet<NSString *> *seenTitles = [NSMutableSet set];

	// 1. Built-in quick settings first (guaranteed exact deep links!)
	size_t nq = sizeof(kQuickSettings) / sizeof(kQuickSettings[0]);
	for (size_t i = 0; i < nq; i++) {
		NSString *tzh = [NSString stringWithUTF8String:kQuickSettings[i].title_zh];
		NSString *ten = [NSString stringWithUTF8String:kQuickSettings[i].title_en];
		NSString *dzh = [NSString stringWithUTF8String:kQuickSettings[i].desc_zh];
		NSString *kws = [NSString stringWithUTF8String:kQuickSettings[i].keywords];
		NSString *url = [NSString stringWithUTF8String:kQuickSettings[i].url];
		NSString *hay = search_strip_spaces([NSString stringWithFormat:@"%@ %@ %@ %@", tzh, ten, dzh, kws]);
		NSString *py = search_to_pinyin([NSString stringWithFormat:@"%@ %@ %@", tzh, dzh, kws]);
		if ([hay containsString:q] || (qpy.length > 0 && [py containsString:qpy])) {
			[top addObject:@{
				@"uid": [NSString stringWithFormat:@"hk.quick.%zu", i],
				@"dom": @"hk.quick",
				@"title": tzh,
				@"desc": dzh,
				@"url": url,
			}];
			[seenTitles addObject:tzh];
		}
	}

	// 2. All cached Spotlight items (1,071 real iOS 27 Settings entries!)
	@synchronized(g_search_cache_lock) {
		for (NSDictionary *e in g_cached_entries) {
			NSString *title = e[@"title"];
			NSString *txt = e[@"txt"];
			NSString *py = e[@"py"];
			if ((txt && [txt containsString:q]) || (qpy.length > 0 && py && [py containsString:qpy])) {
				if ([seenTitles containsObject:title] && ((NSString *)e[@"desc"]).length == 0) {
					continue;
				}
				NSString *tn = search_strip_spaces(title);
				if ([tn containsString:q] || (qpy.length > 0 && [search_to_pinyin(title) containsString:qpy])) {
					[top addObject:e];
				} else {
					[rest addObject:e];
				}
				if (top.count + rest.count >= 80) {
					break;
				}
			}
		}
	}
	[top addObjectsFromArray:rest];
	return top;
}

static NSArray *
local_search_match(NSString *raw_query)
{
	NSArray<NSDictionary *> *entries = local_search_entries(raw_query);
	NSMutableArray *hits = [NSMutableArray arrayWithCapacity:entries.count];
	@synchronized(g_search_cache_lock) {
		for (NSDictionary *e in entries) {
			id it = g_cached_search_items[e[@"uid"]];
			if (it != nil) {
				[hits addObject:it];
			}
		}
	}
	return hits;
}

static const void *kSearchWrappedKey = &kSearchWrappedKey;

static void
wrap_query_start(id self, SEL _cmd, IMP orig_imp)
{
	if (objc_getAssociatedObject(self, kSearchWrappedKey) != nil) {
		((void (*)(id, SEL))orig_imp)(self, _cmd);
		return;
	}
	objc_setAssociatedObject(self, kSearchWrappedKey, @YES, OBJC_ASSOCIATION_RETAIN);
	NSString *clsName = NSStringFromClass([self class]);
	NSString *uq = search_item_str(self, "userQueryString");
	NSString *qs = search_item_str(self, "queryString");
	NSString *qstr = (uq.length > 0) ? uq : (qs ?: uq);
	NSString *qtrim = [qstr ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	BOOL is_empty_q = (qtrim.length == 0);
	BOOL hasFound = NO;
	BOOL hasFoundSingle = NO;
	BOOL hasSugg = [self respondsToSelector:sel_registerName("foundSuggestionsHandler")] &&
	    ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("foundSuggestionsHandler")) != nil;
	__block BOOL delivered_any = NO;
	void (^saved_orig_found)(NSArray *) = nil;

	if ([self respondsToSelector:sel_registerName("foundItemHandler")] &&
	    [self respondsToSelector:sel_registerName("setFoundItemHandler:")]) {
		void (^orig_single)(id) = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("foundItemHandler"));
		if (orig_single != nil) {
			hasFoundSingle = YES;
			void (^wrap_single)(id) = ^(id item) {
				if (item != nil) {
					delivered_any = YES;
					cache_and_log_search_items(@[item], is_empty_q);
				}
				orig_single(item);
			};
			((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setFoundItemHandler:"), wrap_single);
		}
	}

	if ([self respondsToSelector:sel_registerName("foundItemsHandler")] &&
	    [self respondsToSelector:sel_registerName("setFoundItemsHandler:")]) {
		void (^orig_found)(NSArray *) = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("foundItemsHandler"));
		if (orig_found != nil) {
			hasFound = YES;
			saved_orig_found = orig_found;
			void (^wrap_found)(NSArray *) = ^(NSArray *items) {
				if ([items isKindOfClass:[NSArray class]] && items.count > 0) {
					delivered_any = YES;
					cache_and_log_search_items(items, is_empty_q);
				}
				orig_found(items);
			};
			((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setFoundItemsHandler:"), wrap_found);
		}
	}
	search_say(@"start %@ uq='%@' qs='%@' hasFound=%d single=%d sugg=%d cache=%lu",
	    clsName, uq ?: @"(nil)", qs ?: @"(nil)", hasFound, hasFoundSingle, hasSugg, (unsigned long)search_cache_count());
	if ([self respondsToSelector:sel_registerName("completionHandler")] &&
	    [self respondsToSelector:sel_registerName("setCompletionHandler:")]) {
		void (^orig_cb)(NSError *) = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("completionHandler"));
		__weak id wself = self;
		void (^wrap_cb)(NSError *) = ^(NSError *err) {
			id s = wself;
			NSUInteger cnt = 0;
			if (s && [s respondsToSelector:sel_registerName("foundItemCount")]) {
				cnt = ((NSUInteger (*)(id, SEL))objc_msgSend)(s, sel_registerName("foundItemCount"));
			}
			search_say(@"done %@ q='%@' found=%lu delivered=%d err=%@", clsName, qstr ?: @"(nil)",
			    (unsigned long)cnt, delivered_any, err ? err.description : @"nil");
			if (!is_empty_q && !delivered_any && saved_orig_found != nil) {
				NSArray *hits = local_search_match(qtrim);
				search_say(@"local fallback q='%@' hits=%lu (cache=%lu)",
				    qtrim, (unsigned long)hits.count, (unsigned long)search_cache_count());
				if (hits.count > 0) {
					saved_orig_found(hits);
					if (orig_cb) {
						orig_cb(nil);
					}
					return;
				}
			}
			if (orig_cb) {
				orig_cb(err);
			}
		};
		((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setCompletionHandler:"), wrap_cb);
	}
	((void (*)(id, SEL))orig_imp)(self, _cmd);
}

static void
my_csq_start(id self, SEL _cmd)
{
	wrap_query_start(self, _cmd, orig_csq_start);
}

static void
my_cuq_start(id self, SEL _cmd)
{
	wrap_query_start(self, _cmd, orig_cuq_start);
}

static void
my_csq_handle_found(id self, SEL _cmd, NSArray *items)
{
	static int hfi_n;
	if ([items isKindOfClass:[NSArray class]] && items.count > 0) {
		NSString *uq = search_item_str(self, "userQueryString");
		NSString *qs = search_item_str(self, "queryString");
		BOOL is_empty_q = ((uq ?: @"").length == 0 && (qs ?: @"").length == 0);
		cache_and_log_search_items(items, is_empty_q);
		if (hfi_n++ < 12) {
			search_say(@"handleFoundItems %@ count=%lu uq='%@' qs='%@' cache=%lu",
			    NSStringFromClass([self class]), (unsigned long)items.count,
			    uq ?: @"(nil)", qs ?: @"(nil)", (unsigned long)search_cache_count());
		}
	}
	((void (*)(id, SEL, id))orig_csq_handle)(self, _cmd, items);
}

static id
my_cuq_init(id self, SEL _cmd, NSString *qstr, id ctx)
{
	search_say(@"CSUserQuery initWithUserQueryString:'%@' ctx=%@", qstr ?: @"(nil)", NSStringFromClass([ctx class]) ?: @"(nil)");
	return ((id (*)(id, SEL, id, id))orig_cuq_init)(self, _cmd, qstr, ctx);
}

static void
my_csi_index(id self, SEL _cmd, NSArray *items, void (^completion)(NSError *))
{
	NSUInteger n = [items isKindOfClass:[NSArray class]] ? items.count : 0;
	NSString *idxName = [self respondsToSelector:sel_registerName("name")]
	    ? ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("name")) : @"?";
	void (^wrap_cb)(NSError *) = ^(NSError *err) {
		search_say(@"index '%@' items=%lu err=%@", idxName ?: @"?", (unsigned long)n, err ? err.description : @"nil");
		if (completion) {
			completion(err);
		}
	};
	((void (*)(id, SEL, id, id))orig_csi_index)(self, _cmd, items, wrap_cb);
}

static void
my_sc_set_active(UISearchController *self, SEL _cmd, BOOL active)
{
	NSString *txt = self.searchBar.text ?: @"";
	search_say(@"UISearchController setActive:%d (was %d) text='%@'", active, self.isActive, txt);
	((void (*)(id, SEL, BOOL))orig_sc_set_active)(self, _cmd, active);
}

static void
my_sb_set_text(UISearchBar *self, SEL _cmd, NSString *text)
{
	static int sb_n;
	if (sb_n++ < 8) {
		search_say(@"UISearchBar setText:'%@'", text ?: @"(nil)");
	}
	((void (*)(id, SEL, id))orig_sb_set_text)(self, _cmd, text);
}

static void
my_tf_insert(id self, SEL _cmd, NSString *text)
{
	static Class stf;
	static int tf_n;
	if (stf == Nil) {
		stf = objc_getClass("UISearchTextField");
	}
	if (stf != Nil && [self isKindOfClass:stf] && tf_n++ < 8) {
		NSString *cur = [self respondsToSelector:@selector(text)] ? ((id (*)(id, SEL))objc_msgSend)(self, @selector(text)) : nil;
		search_say(@"UISearchTextField insertText:'%@' cur='%@'", text ?: @"(nil)", cur ?: @"");
	}
	((void (*)(id, SEL, id))orig_tf_insert)(self, _cmd, text);
}

static void
run_self_search_probe(void)
{
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)),
	    dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
		Class cuq = objc_getClass("CSUserQuery");
		Class ctxCls = objc_getClass("CSUserQueryContext");
		if (cuq == Nil || ctxCls == Nil) {
			search_say(@"preload FAIL: cuq=%d ctxCls=%d", cuq != Nil, ctxCls != Nil);
			return;
		}
		id ctx = [[ctxCls alloc] init];
		if ([ctx respondsToSelector:sel_registerName("setFetchAttributes:")]) {
			NSArray *attrs = @[@"title", @"displayName", @"contentDescription", @"keywords", @"contentURL"];
			((void (*)(id, SEL, id))objc_msgSend)(ctx, sel_registerName("setFetchAttributes:"), attrs);
		}
		if ([ctx respondsToSelector:sel_registerName("setBundleIDs:")]) {
			((void (*)(id, SEL, id))objc_msgSend)(ctx, sel_registerName("setBundleIDs:"), @[@"com.apple.Preferences"]);
		}
		if ([ctx respondsToSelector:sel_registerName("setDisableSemanticSearch:")]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(ctx, sel_registerName("setDisableSemanticSearch:"), YES);
		}
		if ([ctx respondsToSelector:sel_registerName("setMaxResultCount:")]) {
			((void (*)(id, SEL, NSInteger))objc_msgSend)(ctx, sel_registerName("setMaxResultCount:"), 2000);
		}
		if ([ctx respondsToSelector:sel_registerName("setMaxItemCount:")]) {
			((void (*)(id, SEL, NSInteger))objc_msgSend)(ctx, sel_registerName("setMaxItemCount:"), 2000);
		}
		SEL initSel = sel_registerName("initWithUserQueryString:userQueryContext:");
		if (![cuq instancesRespondToSelector:initSel]) {
			return;
		}
		id q = ((id (*)(id, SEL, id, id))objc_msgSend)([cuq alloc], initSel, @"", ctx);
		if (q == nil) {
			return;
		}
		void (^onItems)(NSArray *) = ^(NSArray *items) {
			cache_and_log_search_items(items, NO);
		};
		void (^onDone)(NSError *) = ^(NSError *err) {
			search_say(@"preload DONE cache=%lu err=%@", (unsigned long)search_cache_count(), err ? err.description : @"nil");
		};
		if ([q respondsToSelector:sel_registerName("setFoundItemsHandler:")]) {
			((void (*)(id, SEL, id))objc_msgSend)(q, sel_registerName("setFoundItemsHandler:"), onItems);
		}
		if ([q respondsToSelector:sel_registerName("setCompletionHandler:")]) {
			((void (*)(id, SEL, id))objc_msgSend)(q, sel_registerName("setCompletionHandler:"), onDone);
		}
		if (orig_cuq_start != NULL) {
			((void (*)(id, SEL))orig_cuq_start)(q, @selector(start));
		} else if (orig_csq_start != NULL) {
			((void (*)(id, SEL))orig_csq_start)(q, @selector(start));
		} else {
			((void (*)(id, SEL))objc_msgSend)(q, @selector(start));
		}
	});
}

/* Native iOS 27-styled Settings Search Results Overlay (triggered by bottom UISearchBarTextField). */
@interface HKSettingsSearchOverlay : UIView <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UIVisualEffectView *bgView;
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UILabel *headerLabel;
@property (nonatomic, strong) UIView *bottomLine;
@property (nonatomic, strong) NSArray<NSDictionary *> *results;
@property (nonatomic, copy) NSString *currentQuery;
@property (nonatomic, weak) UITextField *sourceField;
@property (nonatomic, assign) CGFloat kbHeight;
@end

static HKSettingsSearchOverlay *g_search_overlay;

static UIWindow *
hk_active_window(void)
{
	for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
		if (![sc isKindOfClass:[UIWindowScene class]]) continue;
		UIWindowScene *ws = (UIWindowScene *)sc;
		if (ws.activationState != UISceneActivationStateForegroundActive) continue;
		for (UIWindow *w in ws.windows) {
			if (w.isKeyWindow) return w;
		}
		if (ws.windows.count > 0) return ws.windows.firstObject;
	}
	return UIApplication.sharedApplication.windows.firstObject;
}

@implementation HKSettingsSearchOverlay

- (instancetype)initWithFrame:(CGRect)frame {
	self = [super initWithFrame:frame];
	if (self) {
		/* Transparent outer wrapper — only the upper panel blurs so the floating bottom search bar stays 100% visible & interactive. */
		self.backgroundColor = UIColor.clearColor;
		self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
		self.clipsToBounds = YES;

		UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterial];
		_bgView = [[UIVisualEffectView alloc] initWithEffect:blur];
		_bgView.frame = CGRectZero;
		_bgView.clipsToBounds = YES;
		_bgView.layer.cornerRadius = 22.0;
		_bgView.layer.maskedCorners = kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner;
		[self addSubview:_bgView];

		_headerLabel = [[UILabel alloc] initWithFrame:CGRectZero];
		_headerLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
		_headerLabel.textColor = UIColor.secondaryLabelColor;
		[self addSubview:_headerLabel];

		_table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
		_table.backgroundColor = UIColor.clearColor;
		_table.dataSource = self;
		_table.delegate = self;
		_table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
		_table.rowHeight = UITableViewAutomaticDimension;
		_table.estimatedRowHeight = 56;
		_table.separatorInset = UIEdgeInsetsMake(0, 16, 0, 0);
		[self addSubview:_table];

		_bottomLine = [[UIView alloc] initWithFrame:CGRectZero];
		_bottomLine.backgroundColor = [UIColor.separatorColor colorWithAlphaComponent:0.5];
		[self addSubview:_bottomLine];

		self.results = @[];
	}
	return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
	/* Pass touches below the results panel straight through to the floating search bar & keyboard. */
	if (point.y > CGRectGetMaxY(_bgView.frame)) {
		return nil;
	}
	return [super hitTest:point withEvent:event];
}

- (void)layoutSubviews {
	[super layoutSubviews];
	UIWindow *w = self.window ?: hk_active_window();
	UIEdgeInsets sa = w ? w.safeAreaInsets : self.safeAreaInsets;
	CGFloat top = sa.top + 6;
	CGFloat barTop = 0;
	if (_sourceField != nil && _sourceField.window == w && w != nil) {
		CGRect fr = [_sourceField convertRect:_sourceField.bounds toView:w];
		if (fr.origin.y > top + 80) {
			barTop = fr.origin.y - 16.0;
		}
	}
	CGFloat panelBottom;
	if (barTop > top + 100) {
		panelBottom = barTop;
	} else {
		CGFloat bottomPad = _kbHeight > 0 ? (_kbHeight + 76) : (sa.bottom + 90);
		panelBottom = self.bounds.size.height - bottomPad;
	}
	if (panelBottom < top + 120) panelBottom = top + 120;
	_bgView.frame = CGRectMake(0, 0, self.bounds.size.width, panelBottom);
	_headerLabel.frame = CGRectMake(22, top, self.bounds.size.width - 44, 22);
	_table.frame = CGRectMake(0, top + 24, self.bounds.size.width, panelBottom - (top + 24));
	_bottomLine.frame = CGRectMake(20, panelBottom - 0.5, self.bounds.size.width - 40, 0.5);
}

- (void)updateQuery:(NSString *)q field:(UITextField *)field {
	self.sourceField = field;
	self.currentQuery = q ?: @"";
	NSString *stripped = search_strip_spaces(self.currentQuery);
	if (stripped.length == 0) {
		[self dismiss];
		return;
	}
	NSArray<NSDictionary *> *hits = local_search_entries(self.currentQuery);
	self.results = hits;
	_headerLabel.text = hits.count > 0
	    ? [NSString stringWithFormat:@"搜索「%@」· %lu 项设置", stripped, (unsigned long)hits.count]
	    : [NSString stringWithFormat:@"未找到「%@」相关设置", stripped];
	[_table reloadData];
	if (self.superview == nil) {
		UIWindow *w = hk_active_window();
		if (w != nil) {
			self.frame = w.bounds;
			self.alpha = 0;
			[w addSubview:self];
			[UIView animateWithDuration:0.16 animations:^{
				self.alpha = 1;
			}];
		}
	}
	[self setNeedsLayout];
}

- (void)dismiss {
	if (self.superview != nil) {
		[self removeFromSuperview];
	}
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
	return (NSInteger)self.results.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
	static NSString *cid = @"HKSearchCell";
	UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:cid];
	if (!cell) {
		cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];
		cell.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
		cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		cell.textLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
		cell.detailTextLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
		cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
	}
	NSDictionary *e = self.results[(NSUInteger)ip.row];
	cell.textLabel.text = e[@"title"] ?: @"";
	NSString *desc = e[@"desc"] ?: @"";
	cell.detailTextLabel.text = desc.length > 0 ? desc : nil;
	return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
	[tv deselectRowAtIndexPath:ip animated:YES];
	if ((NSUInteger)ip.row >= self.results.count) return;
	NSDictionary *e = self.results[(NSUInteger)ip.row];
	NSString *urlStr = e[@"url"] ?: @"";
	NSString *uid = e[@"uid"] ?: @"";
	NSString *dom = e[@"dom"] ?: @"";
	NSString *desc = e[@"desc"] ?: @"";
	[self.sourceField resignFirstResponder];
	[self dismiss];
	if (urlStr.length > 0) {
		NSURL *u = [NSURL URLWithString:urlStr];
		if (u != nil) {
			BOOL ok = NO;
			Class wsCls = objc_getClass("LSApplicationWorkspace");
			id ws = (wsCls && [wsCls respondsToSelector:sel_registerName("defaultWorkspace")])
			    ? ((id (*)(id, SEL))objc_msgSend)(wsCls, sel_registerName("defaultWorkspace")) : nil;
			if (ws && [ws respondsToSelector:sel_registerName("openSensitiveURL:withOptions:")]) {
				ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(ws, sel_registerName("openSensitiveURL:withOptions:"), u, nil);
			}
			if (!ok) {
				[UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
				ok = YES;
			}
			search_say(@"OPEN uid='%@' dom='%@' desc='%@' -> '%@' ok=%d", uid, dom, desc, urlStr, ok);
			return;
		}
	}
	search_say(@"OPEN NO_URL uid='%@' dom='%@' desc='%@'", uid, dom, desc);
}

@end

static IMP orig_coord_return;
static BOOL
my_coord_return(id self, SEL _cmd, UITextField *tf)
{
	if (g_search_overlay != nil && g_search_overlay.superview != nil) {
		[tf resignFirstResponder];
		return YES;
	}
	return ((BOOL (*)(id, SEL, id))orig_coord_return)(self, _cmd, tf);
}

static void
ensure_search_overlay(id field)
{
	if (g_search_overlay == nil) {
		g_search_overlay = [[HKSettingsSearchOverlay alloc] initWithFrame:UIScreen.mainScreen.bounds];
	}
	if (orig_coord_return == NULL && field != nil && [field respondsToSelector:@selector(delegate)]) {
		id del = ((id (*)(id, SEL))objc_msgSend)(field, @selector(delegate));
		if (del != nil) {
			Class coord = object_getClass(del);
			if (coord != Nil && class_getInstanceMethod(coord, @selector(textFieldShouldReturn:)) != NULL) {
				BOOL ok = replace(coord, @selector(textFieldShouldReturn:), (IMP)my_coord_return, &orig_coord_return);
				search_say(@"hooked %@ textFieldShouldReturn=%d", NSStringFromClass(coord), ok);
			}
		}
	}
}

static void
install_search_observer(void)
{
	g_search_cache_lock = [[NSObject alloc] init];
	g_cached_search_items = [NSMutableDictionary dictionary];
	g_cached_search_text = [NSMutableDictionary dictionary];
	g_cached_search_pinyin = [NSMutableDictionary dictionary];
	g_cached_entries = [NSMutableArray array];
	unlink("/private/var/tmp/search_trace.log");

	[[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillChangeFrameNotification
	                                                  object:nil
	                                                   queue:[NSOperationQueue mainQueue]
	                                              usingBlock:^(NSNotification *note) {
		if (g_search_overlay == nil) return;
		CGRect endR = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
		UIWindow *w = hk_active_window();
		if (w == nil) return;
		CGRect conv = [w convertRect:endR fromWindow:nil];
		CGFloat overlap = MAX(0, w.bounds.size.height - conv.origin.y);
		g_search_overlay.kbHeight = overlap;
		[g_search_overlay setNeedsLayout];
	}];

	[[NSNotificationCenter defaultCenter] addObserverForName:UITextFieldTextDidChangeNotification
	                                                  object:nil
	                                                   queue:[NSOperationQueue mainQueue]
	                                              usingBlock:^(NSNotification *note) {
		id obj = note.object;
		static Class stf;
		if (stf == Nil) stf = objc_getClass("UISearchTextField");
		if (stf != Nil && [obj isKindOfClass:stf]) {
			NSString *t = [obj respondsToSelector:@selector(text)] ? ((id (*)(id, SEL))objc_msgSend)(obj, @selector(text)) : @"";
			ensure_search_overlay(obj);
			[g_search_overlay updateQuery:t field:(UITextField *)obj];
			static int chg_n;
			if (chg_n++ < 20) {
				search_say(@"textDidChange:'%@' cache=%lu hits=%lu",
				    t ?: @"", (unsigned long)search_cache_count(),
				    (unsigned long)g_search_overlay.results.count);
			}
		}
	}];

	[[NSNotificationCenter defaultCenter] addObserverForName:UITextFieldTextDidEndEditingNotification
	                                                  object:nil
	                                                   queue:[NSOperationQueue mainQueue]
	                                              usingBlock:^(NSNotification *note) {
		id obj = note.object;
		static Class stf;
		if (stf == Nil) stf = objc_getClass("UISearchTextField");
		if (stf != Nil && [obj isKindOfClass:stf]) {
			NSString *t = [obj respondsToSelector:@selector(text)] ? ((id (*)(id, SEL))objc_msgSend)(obj, @selector(text)) : @"";
			if (search_strip_spaces(t ?: @"").length == 0 && g_search_overlay != nil) {
				[g_search_overlay dismiss];
			}
		}
	}];
	Class csq = objc_getClass("CSSearchQuery");
	if (csq == Nil) {
		(void)dlopen("/System/Library/Frameworks/CoreSpotlight.framework/CoreSpotlight", RTLD_LAZY);
		csq = objc_getClass("CSSearchQuery");
	}
	Class cuq = objc_getClass("CSUserQuery");
	BOOL h_csq = NO, h_cuq = NO, h_hfi = NO, h_cuqi = NO, h_csi = NO, h_sb = NO, h_tf = NO;
	if (csq != Nil) {
		h_csq = replace(csq, @selector(start), (IMP)my_csq_start, &orig_csq_start);
		h_hfi = replace(csq, sel_registerName("handleFoundItems:"), (IMP)my_csq_handle_found, &orig_csq_handle);
	}
	if (cuq != Nil && class_getInstanceMethod(cuq, @selector(start)) != NULL) {
		Method m_cuq = class_getInstanceMethod(cuq, @selector(start));
		Method m_csq = csq != Nil ? class_getInstanceMethod(csq, @selector(start)) : NULL;
		if (m_cuq != m_csq) {
			h_cuq = replace(cuq, @selector(start), (IMP)my_cuq_start, &orig_cuq_start);
		} else {
			search_say(@"CSUserQuery shares -start IMP with CSSearchQuery");
		}
		h_cuqi = replace(cuq, sel_registerName("initWithUserQueryString:userQueryContext:"), (IMP)my_cuq_init, &orig_cuq_init);
	}
	Class csi = objc_getClass("CSSearchableIndex");
	if (csi != Nil) {
		h_csi = replace(csi, sel_registerName("indexSearchableItems:completionHandler:"), (IMP)my_csi_index, &orig_csi_index);
	}
	(void)replace([UISearchController class], @selector(setActive:), (IMP)my_sc_set_active, &orig_sc_set_active);
	h_sb = replace([UISearchBar class], @selector(setText:), (IMP)my_sb_set_text, &orig_sb_set_text);
	h_tf = replace([UITextField class], @selector(insertText:), (IMP)my_tf_insert, &orig_tf_insert);
	search_say(@"observer ready: CSSearchQuery=%d CSUserQuery=%d handleFoundItems=%d cuqInit=%d CSSearchableIndex=%d UISearchBar=%d UITextField=%d",
	    h_csq, h_cuq, h_hfi, h_cuqi, h_csi, h_sb, h_tf);
	run_self_search_probe();
}

__attribute__((constructor)) static void
hakios_tweakprefs_init(void)
{
	if (strcmp(getprogname(), "Preferences") != 0) {
		return;
	}
	install_settings_stability_guards();
	install_search_observer();
	BOOL a = replace([UICollectionView class], @selector(layoutSubviews), (IMP)my_layout, &orig_layout);
	BOOL b = replace([UICollectionView class], @selector(didMoveToWindow), (IMP)my_move, &orig_move);
	Class sui = objc_getClass(SUI_CV);
	BOOL c = sui != Nil && class_getInstanceMethod(sui, @selector(layoutSubviews)) != NULL &&
	         replace(sui, @selector(layoutSubviews), (IMP)my_layout_sui, &orig_layout_sui);
	BOOL d = replace(objc_getClass("PSListController"), @selector(init), (IMP)my_list_init, (IMP *)&orig_list_init);
	NSArray *pl = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:PL_DIR error:NULL];
	say(@"built in: layoutSubviews %s, SwiftUI layoutSubviews %s, didMoveToWindow %s, PSListController init %s; "
	    "PreferenceLoader dir has %lu file(s): %@", a ? "hooked" : "MISSING", c ? "hooked" : "MISSING",
	    b ? "hooked" : "MISSING", d ? "hooked" : "MISSING", (unsigned long)pl.count, [pl componentsJoinedByString:@", "]);
	BOOL e = hook_stack();
	say(@"stack: pushes %s, SwiftUI's own %s", e ? "hooked" : "MISSING", orig_sui_push != NULL ? "hooked" : "MISSING");
	wrap_libprefs();                                         // if PreferenceLoader already loaded libprefs
}
