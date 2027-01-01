/*
 * HakiosMetalNM.m: pure NativeMetal V2 CoreAnimation Metal plug-in (HakiosMetal.bundle)
 * for Adreno 840 (SM8850 / popsicle). Retires the legacy metal2vulkan / Turnip Metal
 * bridge and A6XX core completely, shrinking HakiosMetal.bundle from ~24 MiB to <200 KiB.
 *
 * Exports NSPrincipalClass = HakiosMetalDevice (subclass of private _MTLDevice, adopting
 * MTLDeviceSPI). Delegates device creation directly to /hakios/lib/libNativeAdrenoMetalV2.dylib
 * (nm_v2_create_device_for_hakios), keeps lazy EnableOpenGL (EAGLContext) loading for apps
 * that use OpenGL ES 3.1, and keeps the iOS 27 (24A437) CAMetalLayer CAImageQueue unstick.
 *
 * SPDX-License-Identifier: MIT
 */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <IOSurface/IOSurfaceRef.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <os/log.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static void
hm_print(const char *fmt, ...)
{
	char buf[1024];
	int n = snprintf(buf, sizeof(buf), "HakiosMetal[%s %d]: ", getprogname() ?: "?", (int)getpid());
	va_list ap;

	if (n < 0 || n >= (int)sizeof(buf) - 2) {
		return;
	}
	va_start(ap, fmt);
	int m = vsnprintf(buf + n, sizeof(buf) - (size_t)n - 1, fmt, ap);
	va_end(ap);
	if (m < 0) {
		return;
	}
	n += m;
	if (n >= (int)sizeof(buf)) {
		n = (int)sizeof(buf) - 1;
	}
	(void)write(STDERR_FILENO, buf, (size_t)n);
	static int cfd = -1;
	static pthread_mutex_t cfd_mu = PTHREAD_MUTEX_INITIALIZER;
	pthread_mutex_lock(&cfd_mu);
	if (cfd < 0) {
		cfd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	}
	if (cfd >= 0) {
		(void)write(cfd, buf, (size_t)n);
	}
	pthread_mutex_unlock(&cfd_mu);
}

static bool
hm_boot_arg_set(const char *what)
{
	char args[1024] = "";
	size_t size = sizeof(args) - 1;

	return sysctlbyname("kern.bootargs", args, &size, NULL, 0) == 0 && strstr(args, what) != NULL;
}

static bool
hm_listed(const char *list, const char *name)
{
	size_t length = strlen(name), word;

	for (const char *at = list; at != NULL && *at != 0 && *at != ' '; at += word + (at[word] == ',')) {
		word = strcspn(at, ", ");
		if (word == length && strncmp(at, name, length) == 0) {
			return true;
		}
	}
	return false;
}

static bool
hm_window_server(void)
{
	static int is = -1;

	if (is < 0) {
		const char *name = getprogname();
		is = name != NULL && strcmp(name, "backboardd") == 0;
	}
	return is != 0;
}

static bool
hm_owner_app(void)
{
	char path[1024];
	uint32_t size = sizeof(path);

	return _NSGetExecutablePath(path, &size) == 0 &&
	       strstr(path, "/containers/Bundle/Application/") != NULL &&
	       strstr(path, ".appex/") == NULL;
}

#define HM_NOT   "iconservicesagent,MercuryPosterExtension,mediaplaybackd,Photos"
#define HM_SHOWN "cameracaptured,com.apple.photos.ImageConversionService,PosterBoard,faceunlockd,Preferences,AppStore,Maps,com.apple.MapKit.SnapshotService,com.apple.WebKit.GPU,MediaRemoteUI,Weather"

static bool
hm_shown(const char *name)
{
	char args[1024] = "";
	size_t size = sizeof(args) - 1;
	const char *at;

	if (name == NULL) {
		return false;
	}
	if (strcmp(name, "backboardd") == 0) {
		return true;
	}
	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) != 0) {
		args[0] = 0;
	}
	if ((at = strstr(args, "metal_not=")) != NULL && hm_listed(at + 10, name)) {
		return false;
	}
	if ((at = strstr(args, "metal_procs=")) != NULL && hm_listed(at + 12, name)) {
		return true;
	}
	if (strstr(args, "metal_all=0") == NULL) {
		return !hm_listed(HM_NOT, name);
	}
	if (hm_listed(HM_SHOWN, name)) {
		return true;
	}
	return strstr(args, "metal_apps=0") == NULL && hm_owner_app();
}

static bool
hm_nm_allowed(const char *name)
{
	char args[1024] = "";
	size_t size = sizeof(args) - 1;
	const char *at;

	if (sysctlbyname("kern.bootargs", args, &size, NULL, 0) != 0) {
		return access("/hakios/lib/libNativeAdrenoMetalV2.dylib", R_OK) == 0;
	}
	if (strstr(args, "metal_nm=0") != NULL) {
		return false;
	}
	if (name != NULL && (at = strstr(args, "metal_nm_not=")) != NULL && hm_listed(at + 13, name)) {
		return false;
	}
	return true;
}

/* ---------- Lazy OpenGL ES (EnableOpenGL / libhakios-openglcore.dylib) ---------- */

#define HM_GL_CORE "/hakios/lib/libhakios-openglcore.dylib"
static IMP hm_gl_before[3];
static const char *const hm_gl_inits[3] = { "initWithAPI:", "initWithAPI:sharegroup:", "initWithAPI:properties:" };

static id
hm_gl_init(id self, SEL sel, unsigned long api, id extra)
{
	static dispatch_once_t once;
	IMP now;

	dispatch_once(&once, ^{
		void *core = dlopen(HM_GL_CORE, RTLD_NOW | RTLD_GLOBAL);
		hm_print("OpenGL: the app's first context: %s\n", core != NULL ? "the layer is open" : dlerror());
	});
	now = class_getMethodImplementation(objc_getClass("EAGLContext"), sel);
	for (int i = 0; now == (IMP)hm_gl_init && i < 3; i++) {
		if (sel == sel_registerName(hm_gl_inits[i]) && hm_gl_before[i] != NULL) {
			now = hm_gl_before[i];
		}
	}
	return now == (IMP)hm_gl_init ? nil : ((id (*)(id, SEL, unsigned long, id))now)(self, sel, api, extra);
}

static void
hm_gl_wait(void)
{
	static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
	static bool done;
	Class cls = objc_getClass("EAGLContext");

	pthread_mutex_lock(&lock);
	if (!done && cls != Nil) {
		done = true;
		for (uint32_t i = 0; i < _dyld_image_count(); i++) {
			const char *image = _dyld_get_image_name(i);
			if (image != NULL && strstr(image, "libhakios-openglcore") != NULL) {
				cls = Nil;
				break;
			}
		}
		for (int i = 0; cls != Nil && i < 3; i++) {
			Method m = class_getInstanceMethod(cls, sel_registerName(hm_gl_inits[i]));
			if (m != NULL) {
				hm_gl_before[i] = method_getImplementation(m);
				class_replaceMethod(cls, method_getName(m), (IMP)hm_gl_init, method_getTypeEncoding(m));
			}
		}
	}
	pthread_mutex_unlock(&lock);
}

/* ---------- iOS 27 (24A437) CAMetalLayer CAImageQueue unstick ---------- */

static os_unfair_lock hmd_lock = OS_UNFAIR_LOCK_INIT;
static void *hmd_layer;
static ptrdiff_t hmd_layer_priv = -1, hmd_drawable_priv = -1;
static IMP hmd_orig_next, hmd_orig_present, hmd_orig_present_at, hmd_orig_present_after, hmd_orig_dealloc;
static _Atomic uint64_t hmd_inflight_since, hmd_inflight_main, hmd_unstuck;
static bool hmd_known_build, hmd_unstick_on;

struct hmd_queue {
	bool ok;
	unsigned pool, max, entries, waiting, consumed, released;
	bool other;
};

static uint64_t
hmd_us(uint64_t ticks)
{
	static mach_timebase_info_data_t tb;
	if (tb.denom == 0) mach_timebase_info(&tb);
	return ticks * tb.numer / tb.denom / 1000;
}

static bool
hmd_read_mem(uintptr_t addr, void *out, size_t len)
{
	if (addr < 0x100000) return false;
	vm_size_t got = 0;
	return vm_read_overwrite(mach_task_self(), (vm_address_t)addr, (vm_size_t)len, (vm_address_t)out, &got) == KERN_SUCCESS && got == len;
}

static uintptr_t
hmd_peek_ptr(uintptr_t addr)
{
	uintptr_t v = 0;
	return hmd_read_mem(addr, &v, sizeof(v)) ? v : 0;
}

static uint32_t
hmd_peek_u32(uintptr_t addr, bool *ok)
{
	uint32_t v = 0;
	bool r = hmd_read_mem(addr, &v, sizeof(v));
	if (ok) *ok = r;
	return v;
}

static struct hmd_queue
hmd_queue_of(void *layer)
{
	struct hmd_queue s = { 0 };
	if (!hmd_known_build || layer == NULL || hmd_layer_priv < 0) return s;
	uintptr_t priv = hmd_peek_ptr((uintptr_t)layer + (uintptr_t)hmd_layer_priv);
	if (!priv) return s;
	uintptr_t iq = hmd_peek_ptr(priv + 0x58);
	if (!iq) return s;
	bool ok = true;
	uint32_t head = hmd_peek_u32(iq + 0x20, &ok);
	if (!ok) return s;
	s.ok = true;
	s.entries = head & 0xffff;
	return s;
}

static void
hmd_unstick(void *layer, uint64_t blocked_ms)
{
	SEL get = @selector(textureUsage), set = @selector(setTextureUsage:);
	id l = (__bridge id)layer;
	if (![l respondsToSelector:get] || ![l respondsToSelector:set]) return;
	NSUInteger usage = ((NSUInteger (*)(id, SEL))objc_msgSend)(l, get);
	((void (*)(id, SEL, NSUInteger))objc_msgSend)(l, set, usage ^ MTLTextureUsagePixelFormatView);
	((void (*)(id, SEL, NSUInteger))objc_msgSend)(l, set, usage);
	uint64_t n = atomic_fetch_add(&hmd_unstuck, 1) + 1;
	if (n <= 8 || n % 32 == 0) {
		hm_print("drawables: unstick #%llu after %llu ms%s\n",
		    (unsigned long long)n, (unsigned long long)blocked_ms,
		    atomic_load(&hmd_inflight_main) ? " (main thread)" : "");
	}
}

static id
hmd_next(id self, SEL cmd)
{
	uint64_t began = mach_absolute_time(), none = 0;
	bool mine = atomic_compare_exchange_strong(&hmd_inflight_since, &none, began);
	if (mine) atomic_store(&hmd_inflight_main, pthread_main_np());
	os_unfair_lock_lock(&hmd_lock);
	if (hmd_layer != (void *)self) {
		void *old = hmd_layer;
		hmd_layer = (void *)CFRetain((CFTypeRef)self);
		if (old != NULL) CFRelease((CFTypeRef)old);
	}
	os_unfair_lock_unlock(&hmd_lock);
	id drawable = ((id (*)(id, SEL))hmd_orig_next)(self, cmd);
	if (mine) atomic_store(&hmd_inflight_since, 0);
	return drawable;
}

static void hmd_present(id self, SEL cmd) { ((void (*)(id, SEL))hmd_orig_present)(self, cmd); }
static void hmd_present_at(id self, SEL cmd, CFTimeInterval t) { ((void (*)(id, SEL, CFTimeInterval))hmd_orig_present_at)(self, cmd, t); }
static void hmd_present_after(id self, SEL cmd, CFTimeInterval t) { ((void (*)(id, SEL, CFTimeInterval))hmd_orig_present_after)(self, cmd, t); }
static void hmd_dealloc(id self, SEL cmd) { ((void (*)(id, SEL))hmd_orig_dealloc)(self, cmd); }

static void
hmd_tick(void)
{
	static uint64_t last_unstick;
	uint64_t since = atomic_load(&hmd_inflight_since), now = mach_absolute_time(), blocked_ms = 0;
	void *layer;

	os_unfair_lock_lock(&hmd_lock);
	layer = hmd_layer != NULL ? (void *)CFRetain((CFTypeRef)hmd_layer) : NULL;
	os_unfair_lock_unlock(&hmd_lock);
	if (layer == NULL) return;
	if (since != 0 && now > since) {
		blocked_ms = hmd_us(now - since) / 1000;
	}
	if (hmd_unstick_on && blocked_ms >= 200 && hmd_us(now - last_unstick) >= 600000) {
		last_unstick = now;
		(void)hmd_queue_of(layer);
		hmd_unstick(layer, blocked_ms);
	}
	CFRelease((CFTypeRef)layer);
}

static void
hmd_install(void)
{
	static bool done;
	Class layer = objc_getClass("CAMetalLayer"), drawable = objc_getClass("CAMetalDrawable");
	Method m;
	char build[32] = "";
	size_t size = sizeof(build) - 1;

	if (done || layer == Nil || drawable == Nil) return;
	done = true;
	hmd_known_build = sysctlbyname("kern.osversion", build, &size, NULL, 0) == 0 && strcmp(build, "24A437") == 0;
	hmd_unstick_on = hmd_known_build && !hm_boot_arg_set("m2v_unstick=0");
	Ivar a = class_getInstanceVariable(layer, "_priv"), b = class_getInstanceVariable(drawable, "_priv");
	if (a != NULL) hmd_layer_priv = ivar_getOffset(a);
	if (b != NULL) hmd_drawable_priv = ivar_getOffset(b);
	if ((m = class_getInstanceMethod(layer, @selector(nextDrawable))) == NULL) return;
	hmd_orig_next = method_setImplementation(m, (IMP)hmd_next);
	if ((m = class_getInstanceMethod(drawable, @selector(present))) != NULL) hmd_orig_present = method_setImplementation(m, (IMP)hmd_present);
	if ((m = class_getInstanceMethod(drawable, @selector(presentAtTime:))) != NULL)
		hmd_orig_present_at = method_setImplementation(m, (IMP)hmd_present_at);
	if ((m = class_getInstanceMethod(drawable, @selector(presentAfterMinimumDuration:))) != NULL)
		hmd_orig_present_after = method_setImplementation(m, (IMP)hmd_present_after);
	if ((m = class_getInstanceMethod(drawable, sel_registerName("dealloc"))) != NULL)
		hmd_orig_dealloc = method_setImplementation(m, (IMP)hmd_dealloc);
	dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 125 * NSEC_PER_MSEC), 125 * NSEC_PER_MSEC, 15 * NSEC_PER_MSEC);
	dispatch_source_set_event_handler(timer, ^{ hmd_tick(); });
	dispatch_resume(timer);
	hm_print("drawables: unstick %s (build %s, nm-only)\n", hmd_unstick_on ? "on" : "off", build[0] ? build : "?");
}

/* ---------- HakiosMetalDevice (thin NativeMetal V2 loader) ---------- */

@interface _MTLDevice : NSObject
@end

@interface HakiosMetalDevice : _MTLDevice
- (instancetype)initWithAcceleratorPort:(io_service_t)port;
@end

@implementation HakiosMetalDevice

static void
hm_adopt(Class cls, Protocol *proto)
{
	if (cls != Nil && proto != NULL && !class_conformsToProtocol(cls, proto)) {
		class_addProtocol(cls, proto);
	}
}

+ (void)load
{
	hm_adopt(self, objc_getProtocol("MTLDeviceSPI"));
}

- (instancetype)initWithAcceleratorPort:(io_service_t)port
{
	const char *name = getprogname();

	if (!hm_shown(name)) {
		hm_print("%s is not shown the device\n", name ? name : "?");
		return nil;
	}
	if (hm_owner_app() && !hm_boot_arg_set("gl_apps=0")) {
		static dispatch_once_t gl;
		dispatch_once(&gl, ^{ hm_gl_wait(); });
	}
	if (!hm_nm_allowed(name)) {
		hm_print("nativemetal: disabled for %s (legacy metal2vulkan retired)\n", name ? name : "?");
		return nil;
	}
	typedef void *(*nm_v2_create_fn)(io_service_t);
	static nm_v2_create_fn s_nm_create = NULL;
	static dispatch_once_t s_nm_once;
	dispatch_once(&s_nm_once, ^{
		void *h = dlopen("/hakios/lib/libNativeAdrenoMetalV2.dylib", RTLD_LOCAL | RTLD_NOW);
		if (h != NULL) {
			s_nm_create = (nm_v2_create_fn)dlsym(h, "nm_v2_create_device_for_hakios");
		}
		if (s_nm_create == NULL) {
			const char *derr = dlerror() ?: "?";
			hm_print("nativemetal: dlopen/dlsym failed: %s\n", derr);
			os_log(OS_LOG_DEFAULT, "HakiosMetal nativemetal dlopen/dlsym failed for %{public}s: %{public}s",
			    name ?: "?", derr);
		}
	});
	if (s_nm_create == NULL) {
		return nil;
	}
	id device = (id)s_nm_create(port);
	if (device == nil) {
		hm_print("nativemetal: create returned nil for %s (legacy metal2vulkan retired)\n", name ? name : "?");
		return nil;
	}
	hm_print("device: %s (NativeMetal V2, zero-Vulkan, class %s)\n",
	    [[device name] UTF8String], object_getClassName(device));
	os_log(OS_LOG_DEFAULT, "HakiosMetal nativemetal ACTIVE for %{public}s: %{public}s (%{public}s)",
	    name ?: "?", [[device name] UTF8String] ?: "?", object_getClassName(device));
	if (!hm_window_server()) {
		hmd_install();
	}
	return (HakiosMetalDevice *)device;
}

@end
