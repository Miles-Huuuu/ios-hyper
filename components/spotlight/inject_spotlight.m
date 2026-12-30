/*
 * libhakios-spotlight (2026-12-11): built into spotlightknowledged, spotlightknowledged.updater, spotlightknowledged.graph
 * (inject.conf).
 *
 * Settings showed "Optimizing Search and Siri" forever (owner 12-11: it should never show). Settings' row asks
 * SpotlightKnowledge's PipelineCompleteness.currentStatus(); the pipeline never finishes because the knowledge daemon
 * dies at every start (crash signal 5 = Swift fatalError, libswiftCore _assertionFailure):
 *   SpotlightKnowledgeDaemon: "DocumentProcessing directory has unexpected protection class NSURLFileProtectionNone"
 *   (UpdaterDaemon.swift:924)
 * The check (SpotlightKnowledgeDaemon sub_20962b524) reads the directory's NSURLFileProtectionKey and wants
 * NSURLFileProtectionCompleteUntilFirstUserAuthentication (class C, iOS's default for what daemons create). Our /var has
 * no data protection (no Secure Enclave keybag): every file reads as None.
 * Here, in these daemons only, a protection read that answers None (or nothing) answers class C instead. Nothing is
 * written; other programs (MobileAsset's cryptex check wants class D) still see the real answer.
 * Lines on /dev/console: "hakios-spotlight: ...".
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void
say(const char *format, ...)
{
	static int said;
	char line[500];
	int n = snprintf(line, sizeof(line), "hakios-spotlight: %s[%d]: ", getprogname(), getpid());
	va_list ap;

	if (said++ >= 40) {
		return;
	}
	va_start(ap, format);
	n += vsnprintf(line + n, sizeof(line) - (size_t)n, format, ap);
	va_end(ap);
	if (n > (int)sizeof(line) - 2) {
		n = sizeof(line) - 2;
	}
	line[n++] = '\n';
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	if (fd >= 0) {
		write(fd, line, (size_t)n);
		close(fd);
	}
}

static bool
is_none(id value)
{
	return value == nil || [value isEqual:NSURLFileProtectionNone];
}

/* the original of each hooked class (NSURL and any subclass with its own copy) */
#define MAX_HOOKS 12
static struct {
	Class class;
	IMP get, many;
} hooks[MAX_HOOKS];
static unsigned hook_count;

static IMP
original(id self, bool many)
{
	for (Class c = object_getClass(self); c != Nil; c = class_getSuperclass(c)) {
		for (unsigned i = 0; i < hook_count; i++) {
			if (hooks[i].class == c && (many ? hooks[i].many : hooks[i].get) != NULL) {
				return many ? hooks[i].many : hooks[i].get;
			}
		}
	}
	return NULL;
}

/* -[NSURL getResourceValue:forKey:error:] */
static BOOL
get_fn(NSURL *self, SEL _cmd, id *value, NSString *key, NSError **error)
{
	IMP was = original(self, false);
	BOOL ok = was != NULL ? ((BOOL (*)(id, SEL, id *, id, NSError **))was)(self, _cmd, value, key, error) : NO;

	if ([key isEqualToString:NSURLFileProtectionKey] && value != NULL && self.isFileURL && (!ok || is_none(*value))) {
		say("%s: protection %s -> class C (CompleteUntilFirstUserAuthentication)", self.path.UTF8String,
		    ok && *value != nil ? [[*value description] UTF8String] : "(none)");
		*value = NSURLFileProtectionCompleteUntilFirstUserAuthentication;
		if (error != NULL) {
			*error = nil;
		}
		return YES;
	}
	return ok;
}

/* -[NSURL resourceValuesForKeys:error:] */
static NSDictionary *
many_fn(NSURL *self, SEL _cmd, NSArray *keys, NSError **error)
{
	IMP was = original(self, true);
	NSDictionary *real = was != NULL ? ((NSDictionary *(*)(id, SEL, id, NSError **))was)(self, _cmd, keys, error) : nil;

	if (![keys containsObject:NSURLFileProtectionKey] || !self.isFileURL || !is_none(real[NSURLFileProtectionKey])) {
		return real;
	}
	if (real == nil && error != NULL && *error != nil) {
		return real;    /* (a real failure, e.g. the file is not there) */
	}
	NSMutableDictionary *answer = real != nil ? [real mutableCopy] : [NSMutableDictionary dictionary];

	answer[NSURLFileProtectionKey] = NSURLFileProtectionCompleteUntilFirstUserAuthentication;
	say("%s: protection (of %lu keys) -> class C", self.path.UTF8String, (unsigned long)keys.count);
	return answer;
}

static IMP attrs_was;

/* -[NSFileManager attributesOfItemAtPath:error:] (NSFileProtectionKey), in case a check takes that way */
static NSDictionary *
attrs_fn(NSFileManager *self, SEL _cmd, NSString *path, NSError **error)
{
	NSDictionary *real = ((NSDictionary *(*)(id, SEL, id, NSError **))attrs_was)(self, _cmd, path, error);
	id protection = real[NSFileProtectionKey];

	if (real == nil || !(protection == nil || [protection isEqual:NSFileProtectionNone])) {
		return real;
	}
	NSMutableDictionary *answer = [real mutableCopy];

	answer[NSFileProtectionKey] = NSFileProtectionCompleteUntilFirstUserAuthentication;
	return answer;
}

/* class's OWN copy of the two NSURL methods (not inherited ones) */
static void
hook_class(Class class)
{
	SEL get = sel_registerName("getResourceValue:forKey:error:"), many = sel_registerName("resourceValuesForKeys:error:");
	unsigned count = 0;
	Method *methods = class_copyMethodList(class, &count);
	IMP got = NULL, gotmany = NULL;

	for (unsigned i = 0; i < count; i++) {
		if (method_getName(methods[i]) == get) {
			got = method_setImplementation(methods[i], (IMP)get_fn);
		} else if (method_getName(methods[i]) == many) {
			gotmany = method_setImplementation(methods[i], (IMP)many_fn);
		}
	}
	free(methods);
	if ((got != NULL || gotmany != NULL) && hook_count < MAX_HOOKS) {
		hooks[hook_count].class = class;
		hooks[hook_count].get = got;
		hooks[hook_count].many = gotmany;
		hook_count++;
		say("-[%s ...]: %s%s", class_getName(class), got ? "getResourceValue " : "", gotmany ? "resourceValuesForKeys" : "");
	}
}

/* Fallback for RequiredAssets_zh_Hans.bundle staged under /hakios/share/ when system27.apfs lacks zh_Hans models. */
#define ZH_HANS_SHARE @"/hakios/share/RequiredAssets_zh_Hans.bundle"

static NSString *
zh_hans_fallback_path(NSBundle *bundle, NSString *name, NSString *ext, NSString *sub)
{
	if (!name.length) {
		return nil;
	}
	NSString *bp = bundle.bundlePath;
	if (!bp || ![bp containsString:@"RequiredAssets_zh_Hans.bundle"]) {
		return nil;
	}
	NSString *file = (ext.length > 0 && [[name pathExtension] caseInsensitiveCompare:ext] != NSOrderedSame)
	    ? [name stringByAppendingPathExtension:ext]
	    : name;
	NSString *dir = sub.length ? [ZH_HANS_SHARE stringByAppendingPathComponent:sub] : ZH_HANS_SHARE;
	NSString *cand = [dir stringByAppendingPathComponent:file];
	if (access(cand.UTF8String, R_OK) == 0) {
		static int zh_hit_said;
		if (zh_hit_said++ < 10) {
			say("zh_Hans fallback HIT: %s", cand.UTF8String);
		}
		return cand;
	}
	static int zh_miss_said;
	if (zh_miss_said++ < 10) {
		say("zh_Hans fallback MISS: %s", cand.UTF8String);
	}
	return nil;
}

static NSString *(*orig_b_path)(id, SEL, NSString *, NSString *);
static NSString *my_b_path(id self, SEL _cmd, NSString *name, NSString *ext)
{
	NSString *r = orig_b_path(self, _cmd, name, ext);
	return r ?: zh_hans_fallback_path((NSBundle *)self, name, ext, nil);
}

static NSString *(*orig_b_path_dir)(id, SEL, NSString *, NSString *, NSString *);
static NSString *my_b_path_dir(id self, SEL _cmd, NSString *name, NSString *ext, NSString *sub)
{
	NSString *r = orig_b_path_dir(self, _cmd, name, ext, sub);
	return r ?: zh_hans_fallback_path((NSBundle *)self, name, ext, sub);
}

static NSURL *(*orig_b_url)(id, SEL, NSString *, NSString *);
static NSURL *my_b_url(id self, SEL _cmd, NSString *name, NSString *ext)
{
	NSURL *r = orig_b_url(self, _cmd, name, ext);
	if (r != nil) return r;
	NSString *p = zh_hans_fallback_path((NSBundle *)self, name, ext, nil);
	return p ? [NSURL fileURLWithPath:p] : nil;
}

static NSURL *(*orig_b_url_dir)(id, SEL, NSString *, NSString *, NSString *);
static NSURL *my_b_url_dir(id self, SEL _cmd, NSString *name, NSString *ext, NSString *sub)
{
	NSURL *r = orig_b_url_dir(self, _cmd, name, ext, sub);
	if (r != nil) return r;
	NSString *p = zh_hans_fallback_path((NSBundle *)self, name, ext, sub);
	return p ? [NSURL fileURLWithPath:p] : nil;
}

static void
swizzle_bundle_zh_hans(void)
{
	if (access(ZH_HANS_SHARE.UTF8String, R_OK) != 0) {
		return;
	}
	Class b = [NSBundle class];
	Method m1 = class_getInstanceMethod(b, @selector(pathForResource:ofType:));
	if (m1) orig_b_path = (typeof(orig_b_path))method_setImplementation(m1, (IMP)my_b_path);
	Method m2 = class_getInstanceMethod(b, @selector(pathForResource:ofType:inDirectory:));
	if (m2) orig_b_path_dir = (typeof(orig_b_path_dir))method_setImplementation(m2, (IMP)my_b_path_dir);
	Method m3 = class_getInstanceMethod(b, @selector(URLForResource:withExtension:));
	if (m3) orig_b_url = (typeof(orig_b_url))method_setImplementation(m3, (IMP)my_b_url);
	Method m4 = class_getInstanceMethod(b, @selector(URLForResource:withExtension:subdirectory:));
	if (m4) orig_b_url_dir = (typeof(orig_b_url_dir))method_setImplementation(m4, (IMP)my_b_url_dir);
}

static BOOL
ret_yes_bool(id self __unused, SEL _cmd __unused)
{
	return YES;
}

static IMP orig_sdlock_start;

static void
trigger_sdlock_handlers(id handler)
{
	if (handler == nil) {
		return;
	}
	static const char *const hnames[] = {
		"handleFirstUnlock",
		"handleMigrationComplete",
		"handleFirstUnlockHomeScreen",
		"handleFirstUnlockInSpringBoard",
	};
	unsigned fired = 0;
	for (size_t i = 0; i < sizeof(hnames) / sizeof(hnames[0]); i++) {
		SEL s = sel_registerName(hnames[i]);
		if ([handler respondsToSelector:s]) {
			((void (*)(id, SEL))objc_msgSend)(handler, s);
			fired++;
		}
	}
	say("SDLockHandler start -> triggered %u unlock/migration handlers", fired);
}

static void
my_sdlock_start(id self, SEL _cmd)
{
	if (orig_sdlock_start != NULL) {
		((void (*)(id, SEL))orig_sdlock_start)(self, _cmd);
	}
	__strong id kept = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC),
	    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		trigger_sdlock_handlers(kept);
	});
}

static void
post_first_unlock_notifications(void)
{
	static const struct {
		const char *name;
		uint64_t state;
	} notes[] = {
		{ "com.apple.spotlight.index.firstUnlock", 1 },
		{ "com.apple.mobile.keybagd.first_unlock", 1 },
		{ "com.apple.springboard.homescreenunlocked", 1 },
		{ "com.apple.mobile.keybagd.lock_status", 0 },
		{ "com.apple.springboard.lockstate", 0 },
	};
	for (size_t i = 0; i < sizeof(notes) / sizeof(notes[0]); i++) {
		int tok = 0;
		if (notify_register_check(notes[i].name, &tok) == NOTIFY_STATUS_OK) {
			(void)notify_set_state(tok, notes[i].state);
			(void)notify_cancel(tok);
		}
		(void)notify_post(notes[i].name);
	}
}

static void
unblock_indexer_first_unlock(void)
{
	int (*fn_lock)(CFDictionaryRef) = (int (*)(CFDictionaryRef))dlsym(RTLD_DEFAULT, "MKBGetDeviceLockState");
	int (*fn_usb)(void) = (int (*)(void))dlsym(RTLD_DEFAULT, "MKBDeviceUnlockedSinceBoot");
	int ls = fn_lock ? fn_lock(NULL) : -99;
	int usb = fn_usb ? fn_usb() : -99;

	const char *const sels[] = {
		"unlocked",
		"unlockedSinceBoot",
		"cxUnlocked",
		"migrationComplete",
		"firstUnlockedInSB",
		"checkMigrationComplete",
		"deviceFirstUnlockedInMKB",
		"deviceFirstUnlockedInSB",
		"deviceFirstUnlocked",
		"deviceCXUnlocked",
		"deviceUnlocked",
	};
	unsigned hooked = 0;
	bool sdlock_start_hooked = false;
	unsigned count = 0;
	Class *classes = objc_copyClassList(&count);
	for (unsigned i = 0; i < count; i++) {
		const char *cn = class_getName(classes[i]);
		if (cn == NULL || (strstr(cn, "SDLockHandler") == NULL &&
		    strstr(cn, "SDController") == NULL && strstr(cn, "CoreSpotlight") == NULL &&
		    strstr(cn, "SpotlightIndexer") == NULL && strstr(cn, "MDSearchableIndex") == NULL)) {
			continue;
		}
		if (strcmp(cn, "SDLockHandler") == 0 && orig_sdlock_start == NULL) {
			Method ms = class_getInstanceMethod(classes[i], sel_registerName("start"));
			if (ms != NULL) {
				orig_sdlock_start = method_setImplementation(ms, (IMP)my_sdlock_start);
				sdlock_start_hooked = (orig_sdlock_start != NULL);
			}
		}
		Class sup = class_getSuperclass(classes[i]);
		for (size_t j = 0; j < sizeof(sels) / sizeof(sels[0]); j++) {
			SEL s = sel_registerName(sels[j]);
			Method m = class_getInstanceMethod(classes[i], s);
			if (m != NULL && (sup == Nil || m != class_getInstanceMethod(sup, s))) {
				method_setImplementation(m, (IMP)ret_yes_bool);
				hooked++;
			}
		}
	}
	free(classes);
	post_first_unlock_notifications();
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
	    dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
		post_first_unlock_notifications();
		Class lhc = objc_getClass("SDLockHandler");
		SEL sh = sel_registerName("sharedLockHandler");
		if (lhc != Nil && [lhc respondsToSelector:sh]) {
			id lh = ((id (*)(id, SEL))objc_msgSend)(lhc, sh);
			if (lh != nil) {
				trigger_sdlock_handlers(lh);
			}
		}
	});
	say("unlock gate: MKB lockState=%d unlockedSinceBoot=%d, hooked=%u, sdlock_start=%d, posted firstUnlock",
	    ls, usb, hooked, sdlock_start_hooked ? 1 : 0);
}

__attribute__((constructor))
static void
spotlight_init(void)
{
	const char *prog = getprogname() ?: "";
	swizzle_bundle_zh_hans();
	if (strcmp(prog, "Preferences") == 0) {
		return;
	}
	Class base = [NSURL class];
	unsigned count = 0;
	Class *classes = objc_copyClassList(&count);

	hook_class(base);
	for (unsigned i = 0; i < count; i++) {
		Class c = classes[i];

		if (c == base) {
			continue;
		}
		for (Class s = class_getSuperclass(c); s != Nil; s = class_getSuperclass(s)) {
			if (s == base) {
				hook_class(c);
				break;
			}
		}
	}
	free(classes);
	{
		Method m = class_getInstanceMethod([NSFileManager class], @selector(attributesOfItemAtPath:error:));

		if (m != NULL) {
			attrs_was = method_setImplementation(m, (IMP)attrs_fn);
		}
	}
	say("loaded: file protection None reads as class C here (%u URL classes)", hook_count);
	if (strcmp(prog, "searchd") == 0 || strcmp(prog, "CoreSpotlightService") == 0 ||
	    strcmp(prog, "com.apple.spotlight.IndexAgent") == 0) {
		unblock_indexer_first_unlock();
	}
	/*
	 * (all298) the knowledge daemon now runs (all297), but Settings' "Optimizing Search and Siri" row stayed (owner 12-11):
	 * the pipeline is far from complete and may never be here. Apple's own override of the completeness level
	 * (SpotlightKnowledge: domain com.apple.SpotlightKnowledge, key PipelineCompletenessOverride, levels minimal / partial /
	 * substantial / complete) set to "complete" -> PipelineCompleteness reports done -> the row's progressDisplay hidden.
	 * Through cfprefsd (the domain's other keys stay). Owner: the row should never show.
	 */
	if (strncmp(getprogname(), "spotlightknowledged", 19) == 0) {
		CFStringRef domain = CFSTR("com.apple.SpotlightKnowledge"), key = CFSTR("PipelineCompletenessOverride");
		CFPropertyListRef now = CFPreferencesCopyAppValue(key, domain);
		bool set = now == NULL || CFGetTypeID(now) != CFStringGetTypeID() ||
		    CFStringCompare((CFStringRef)now, CFSTR("complete"), 0) != kCFCompareEqualTo;

		if (set) {
			CFPreferencesSetAppValue(key, CFSTR("complete"), domain);
			CFPreferencesAppSynchronize(domain);
		}
		say("com.apple.SpotlightKnowledge PipelineCompletenessOverride = \"complete\" (%s)", set ? "set now" : "already");
		if (now != NULL) {
			CFRelease(now);
		}
	}
}
