/* SPDX-License-Identifier: MIT */
/*
 * hakios_rec.m -> /hakios/bin/hakios-rec
 *
 * Lightweight background voice recorder launched on demand by reard when the user
 * triggers Settings > Xiaomi > Accessibility > long-press Volume Up (or the Recordings
 * page button). Idle CPU = 0% (no daemon runs while not recording).
 *
 * Saves 48 kHz 16-bit mono PCM WAV files into Files > On My iPhone > Recordings
 * (group.com.apple.FileProvider.LocalStorage/File Provider Storage/Recordings/),
 * owned by mobile (501:501) so both Files and Settings can read, play, share, and delete.
 *
 * Stop cleanly by sending SIGTERM (or running `hakios-rec --stop`).
 * Signed with components/audio/record_test.entitlements (kTCCServiceMicrophone).
 */
#import <Foundation/Foundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define APP_GROUP_ROOT   "/var/mobile/Containers/Shared/AppGroup"
#define LOCAL_GROUP_ID   @"group.com.apple.FileProvider.LocalStorage"
#define FALLBACK_STORAGE "/var/mobile/Containers/Shared/AppGroup/EAE98FEA-A6DD-467C-B443-7C0FB2D03B42/File Provider Storage"
#define DIR_HINT_FILE    "/var/mobile/Library/Preferences/com.hakios.recordings.dir"
#define PID_FILE         "/var/mobile/tmp/hakios-rec.pid"
#define CUR_FILE         "/var/mobile/tmp/hakios-rec.current"
#define LOCK_FILE        "/var/mobile/tmp/hakios-rec.lock"
#define STATE_NOTIFY     "com.hakios.action.record.state"
#define AVFAUDIO_PATH    "/System/Library/Frameworks/AVFAudio.framework/AVFAudio"
#define REC_SAMPLE_RATE  48000
#define REC_MAX_SECONDS  3600.0
#define MOBILE_UID       501
#define MOBILE_GID       501

#define REC_LOG_FILE     "/var/mobile/tmp/hakios-rec.log"

@protocol HKAVPortProto <NSObject>
- (NSString *)portName;
- (NSString *)portType;
@end

@protocol HKAVRouteProto <NSObject>
- (NSArray<id<HKAVPortProto>> *)inputs;
- (NSArray<id<HKAVPortProto>> *)outputs;
@end

@protocol HKAVSessionProto <NSObject>
- (BOOL)setCategory:(id)category error:(NSError *__autoreleasing *)outError;
- (BOOL)setAllowHapticsAndSystemSoundsDuringRecording:(BOOL)inValue error:(NSError *__autoreleasing *)outError;
- (BOOL)setActive:(BOOL)active error:(NSError *__autoreleasing *)outError;
- (BOOL)isInputAvailable;
- (NSUInteger)recordPermission;
- (double)sampleRate;
- (NSInteger)inputNumberOfChannels;
- (NSTimeInterval)IOBufferDuration;
- (id<HKAVRouteProto>)currentRoute;
@end

typedef struct {
	double   mSampleRate;
	uint32_t mFormatID;
	uint32_t mFormatFlags;
	uint32_t mBytesPerPacket;
	uint32_t mFramesPerPacket;
	uint32_t mBytesPerFrame;
	uint32_t mChannelsPerFrame;
	uint32_t mBitsPerChannel;
	uint32_t mReserved;
} HKASBD;

@protocol HKAVFormatProto <NSObject>
- (const HKASBD *)streamDescription;
@end

@protocol HKAVInputNodeProto <NSObject>
- (id<HKAVFormatProto>)inputFormatForBus:(NSUInteger)bus;
@end

@protocol HKAVEngineProto <NSObject>
- (id<HKAVInputNodeProto>)inputNode;
@end

static void rsay(const char *fmt, ...) __printflike(1, 2);

static void
log_audio_diag(id<HKAVSessionProto> session)
{
	NSInteger ch = [session respondsToSelector:@selector(inputNumberOfChannels)] ? [session inputNumberOfChannels] : -1;
	double iob = [session respondsToSelector:@selector(IOBufferDuration)] ? [session IOBufferDuration] : -1.0;
	rsay("diag inCh=%ld ioBuf=%.4f", (long)ch, iob);

	Class engCls = NSClassFromString(@"AVAudioEngine");
	if (engCls != Nil) {
		id<HKAVEngineProto> eng = [[engCls alloc] init];
		id<HKAVInputNodeProto> inNode = [eng respondsToSelector:@selector(inputNode)] ? [eng inputNode] : nil;
		id<HKAVFormatProto> fmt = (inNode != nil && [inNode respondsToSelector:@selector(inputFormatForBus:)])
		    ? [inNode inputFormatForBus:0] : nil;
		const HKASBD *asbd = (fmt != nil && [fmt respondsToSelector:@selector(streamDescription)])
		    ? [fmt streamDescription] : NULL;
		if (asbd != NULL) {
			rsay("diag engine_in sr=%.0f id=%#x flags=%#x bpf=%u ch=%u bits=%u",
			    asbd->mSampleRate, asbd->mFormatID, asbd->mFormatFlags,
			    asbd->mBytesPerFrame, asbd->mChannelsPerFrame, asbd->mBitsPerChannel);
		} else {
			rsay("diag engine_in asbd=NULL");
		}
	}

	void *at = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_NOW);
	typedef int32_t (*af_create_fn)(CFURLRef, uint32_t, const HKASBD *, uint32_t, void **);
	typedef int32_t (*af_close_fn)(void *);
	af_create_fn afCreate = at ? (af_create_fn)dlsym(at, "AudioFileCreateWithURL") : NULL;
	af_close_fn afClose = at ? (af_close_fn)dlsym(at, "AudioFileClose") : NULL;
	if (afCreate != NULL && afClose != NULL) {
		HKASBD wav = {
			.mSampleRate = 48000.0,
			.mFormatID = (uint32_t)'lpcm',
			.mFormatFlags = (1u << 2) | (1u << 3), /* SignedInteger | Packed */
			.mBytesPerPacket = 2,
			.mFramesPerPacket = 1,
			.mBytesPerFrame = 2,
			.mChannelsPerFrame = 1,
			.mBitsPerChannel = 16,
		};
		const char *pp = "/var/mobile/tmp/hakios_afprobe.wav";
		unlink(pp);
		NSURL *pu = [NSURL fileURLWithPath:@"/var/mobile/tmp/hakios_afprobe.wav"];
		void *af = NULL;
		int32_t st = afCreate((__bridge CFURLRef)pu, (uint32_t)'WAVE', &wav, 1u /* kAudioFileFlags_EraseFile */, &af);
		if (st == 0 && af != NULL) {
			(void)afClose(af);
		}
		unlink(pp);
		rsay("diag AudioFileCreate(WAVE 48k16m) st=%d (%#x)", st, (uint32_t)st);
	}
}

@protocol HKAVRecorderProto <NSObject>
- (instancetype)initWithURL:(NSURL *)url settings:(NSDictionary *)settings error:(NSError *__autoreleasing *)outError;
- (BOOL)prepareToRecord;
- (BOOL)recordForDuration:(NSTimeInterval)duration;
- (BOOL)isRecording;
- (void)stop;
@end

static void
rsay(const char *fmt, ...) __printflike(1, 2);
static void
rsay(const char *fmt, ...)
{
	char line[512];
	int n = snprintf(line, sizeof(line), "[%ld] hakios-rec: ", (long)time(NULL));
	va_list ap;

	va_start(ap, fmt);
	n += vsnprintf(line + n, sizeof(line) - (size_t)n, fmt, ap);
	va_end(ap);
	if (n > (int)sizeof(line) - 2) {
		n = (int)sizeof(line) - 2;
	}
	line[n++] = '\n';
	int fd = open("/dev/console", O_WRONLY | O_NOCTTY | O_NONBLOCK);
	if (fd >= 0) {
		(void)write(fd, line, (size_t)n);
		close(fd);
	}
	mkdir("/var/mobile/tmp", 0700);
	chown("/var/mobile/tmp", MOBILE_UID, MOBILE_GID);
	struct stat lst;
	int lflags = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC;
	if (stat(REC_LOG_FILE, &lst) == 0 && lst.st_size > 65536) {
		lflags = O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC;
	}
	int lfd = open(REC_LOG_FILE, lflags, 0644);
	if (lfd >= 0) {
		(void)write(lfd, line, (size_t)n);
		close(lfd);
		chown(REC_LOG_FILE, MOBILE_UID, MOBILE_GID);
	}
}

static void
publish_state(uint64_t recording)
{
	static int tok = NOTIFY_TOKEN_INVALID;
	if (tok == NOTIFY_TOKEN_INVALID) {
		(void)notify_register_check(STATE_NOTIFY, &tok);
	}
	if (tok != NOTIFY_TOKEN_INVALID) {
		(void)notify_set_state(tok, recording);
	}
	(void)notify_post(STATE_NOTIFY);
}

static NSString *
find_recordings_dir(void)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *root = @APP_GROUP_ROOT;
	NSString *storage = nil;

	NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:root error:nil];
	for (NSString *name in entries) {
		NSString *metaPath = [[root stringByAppendingPathComponent:name]
		    stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
		NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
		if ([meta isKindOfClass:[NSDictionary class]] &&
		    [meta[@"MCMMetadataIdentifier"] isEqual:LOCAL_GROUP_ID]) {
			storage = [[root stringByAppendingPathComponent:name]
			    stringByAppendingPathComponent:@"File Provider Storage"];
			break;
		}
	}
	if (storage == nil) {
		storage = @FALLBACK_STORAGE;
	}
	NSString *recDir = [storage stringByAppendingPathComponent:@"录音"];
	NSString *oldDir = [storage stringByAppendingPathComponent:@"Recordings"];
	BOOL isDir = NO;
	if (![fm fileExistsAtPath:recDir isDirectory:&isDir] || !isDir) {
		NSError *err = nil;
		if (![fm createDirectoryAtPath:recDir withIntermediateDirectories:YES attributes:nil error:&err]) {
			rsay("mkdir %s failed: %s", recDir.UTF8String, err.localizedDescription.UTF8String);
			/* Last-resort fallback inside /var/mobile/Media/录音 */
			recDir = @"/var/mobile/Media/录音";
			[fm createDirectoryAtPath:recDir withIntermediateDirectories:YES attributes:nil error:nil];
		}
	}
	/* One-time migration of existing files from legacy Recordings/ to 录音/. */
	BOOL oldIsDir = NO;
	if (![recDir isEqualToString:oldDir] && [fm fileExistsAtPath:oldDir isDirectory:&oldIsDir] && oldIsDir) {
		for (NSString *fn in [fm contentsOfDirectoryAtPath:oldDir error:nil]) {
			NSString *low = fn.lowercaseString;
			if (![low hasSuffix:@".wav"] && ![low hasSuffix:@".m4a"] && ![low hasSuffix:@".caf"]) {
				continue;
			}
			NSString *src = [oldDir stringByAppendingPathComponent:fn];
			NSString *dst = [recDir stringByAppendingPathComponent:fn];
			if (![fm fileExistsAtPath:dst]) {
				if (rename(src.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
					if ([fm copyItemAtPath:src toPath:dst error:nil]) {
						[fm removeItemAtPath:src error:nil];
					}
				}
				chmod(dst.fileSystemRepresentation, 0644);
				chown(dst.fileSystemRepresentation, MOBILE_UID, MOBILE_GID);
			}
		}
	}
	chmod(storage.fileSystemRepresentation, 0755);
	chown(storage.fileSystemRepresentation, MOBILE_UID, MOBILE_GID);
	chmod(recDir.fileSystemRepresentation, 0755);
	chown(recDir.fileSystemRepresentation, MOBILE_UID, MOBILE_GID);

	/* Hint file so Settings (Preferences) finds the exact folder reliably. */
	[recDir writeToFile:@DIR_HINT_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
	chmod(DIR_HINT_FILE, 0644);
	chown(DIR_HINT_FILE, MOBILE_UID, MOBILE_GID);
	return recDir;
}

static id
av_const(const char *name)
{
	void *fw = dlopen(AVFAUDIO_PATH, RTLD_NOW);
	__unsafe_unretained id *sym = fw ? (__unsafe_unretained id *)dlsym(fw, name) : NULL;
	return sym ? *sym : nil;
}

static id<HKAVSessionProto>
av_shared_session(void)
{
	dlopen(AVFAUDIO_PATH, RTLD_NOW);
	Class sessCls = NSClassFromString(@"AVAudioSession");
	SEL sel = sel_registerName("sharedInstance");
	if (sessCls == Nil || ![sessCls respondsToSelector:sel]) {
		return nil;
	}
	return ((id (*)(id, SEL))objc_msgSend)(sessCls, sel);
}

static bool
session_up(void)
{
	id<HKAVSessionProto> session = av_shared_session();
	id cat = av_const("AVAudioSessionCategoryPlayAndRecord");
	if (session == nil || cat == nil) {
		rsay("no AVAudioSession (sess=%d cat=%d)", session != nil, cat != nil);
		return false;
	}
	if ([session respondsToSelector:@selector(recordPermission)]) {
		NSUInteger perm = [session recordPermission];
		rsay("recordPermission=%c%c%c%c (%#lx)",
		    (int)((perm >> 24) & 0xff), (int)((perm >> 16) & 0xff),
		    (int)((perm >> 8) & 0xff), (int)(perm & 0xff), (unsigned long)perm);
	}
	NSError *err = nil;
	BOOL ok = [session setCategory:cat error:&err];
	rsay("setCategory PlayAndRecord -> %d%s%s", ok ? 1 : 0, ok ? "" : " err=", ok ? "" : (err.description.UTF8String ?: "?"));
	if (!ok) {
		return false;
	}
	err = nil;
	BOOL hok = [session setAllowHapticsAndSystemSoundsDuringRecording:YES error:&err];
	rsay("setAllowHaptics -> %d%s%s", hok ? 1 : 0, hok ? "" : " err=", hok ? "" : (err.description.UTF8String ?: "?"));
	err = nil;
	ok = [session setActive:YES error:&err];
	rsay("setActive(YES) -> %d%s%s", ok ? 1 : 0, ok ? "" : " err=", ok ? "" : (err.description.UTF8String ?: "?"));
	if (!ok) {
		return false;
	}
	BOOL inAvail = [session isInputAvailable];
	double srate = [session respondsToSelector:@selector(sampleRate)] ? [session sampleRate] : 0.0;
	NSInteger inCh = [session respondsToSelector:@selector(inputNumberOfChannels)] ? [session inputNumberOfChannels] : -1;
	double ioBuf = [session respondsToSelector:@selector(IOBufferDuration)] ? [session IOBufferDuration] : -1.0;
	rsay("isInputAvailable=%d sampleRate=%.0f inCh=%ld ioBuf=%.4f", inAvail ? 1 : 0, srate, (long)inCh, ioBuf);
	if ([session respondsToSelector:@selector(currentRoute)]) {
		id<HKAVRouteProto> route = [session currentRoute];
		NSArray<id<HKAVPortProto>> *ins = [route respondsToSelector:@selector(inputs)] ? [route inputs] : nil;
		NSArray<id<HKAVPortProto>> *outs = [route respondsToSelector:@selector(outputs)] ? [route outputs] : nil;
		rsay("route in=%lu(%s) out=%lu(%s)",
		    (unsigned long)ins.count, ins.count > 0 ? ([ins[0] portName].UTF8String ?: "?") : "none",
		    (unsigned long)outs.count, outs.count > 0 ? ([outs[0] portName].UTF8String ?: "?") : "none");
	}
	return true;
}

static void
write_pid_files(const char *path)
{
	mkdir("/var/mobile/tmp", 0700);
	chown("/var/mobile/tmp", MOBILE_UID, MOBILE_GID);
	NSString *pidStr = [NSString stringWithFormat:@"%d\n", getpid()];
	[pidStr writeToFile:@PID_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
	chmod(PID_FILE, 0644);
	chown(PID_FILE, MOBILE_UID, MOBILE_GID);
	if (path != NULL) {
		NSString *curStr = [NSString stringWithUTF8String:path];
		[curStr writeToFile:@CUR_FILE atomically:YES encoding:NSUTF8StringEncoding error:nil];
		chmod(CUR_FILE, 0644);
		chown(CUR_FILE, MOBILE_UID, MOBILE_GID);
	}
}

static void
clear_pid_files(void)
{
	unlink(PID_FILE);
	unlink(CUR_FILE);
}

static volatile sig_atomic_t g_stop;

int
main(int argc, char **argv)
{
	@autoreleasepool {
		if (argc > 1 && strcmp(argv[1], "--stop") == 0) {
			NSString *s = [NSString stringWithContentsOfFile:@PID_FILE encoding:NSUTF8StringEncoding error:nil];
			pid_t pid = s ? (pid_t)[s intValue] : 0;
			if (pid > 1 && kill(pid, SIGTERM) == 0) {
				rsay("sent SIGTERM to pid %d", (int)pid);
				return 0;
			}
			clear_pid_files();
			publish_state(0);
			return 1;
		}
		if (argc > 2 && strcmp(argv[1], "--delete") == 0) {
			NSString *base = [NSString stringWithUTF8String:argv[2]];
			if (base.length == 0 || [base containsString:@"/"] || [base containsString:@".."] ||
			    (![base.lowercaseString hasSuffix:@".wav"] && ![base.lowercaseString hasSuffix:@".m4a"])) {
				rsay("refused invalid delete target");
				return 2;
			}
			NSString *dir = find_recordings_dir();
			NSString *target = [dir stringByAppendingPathComponent:base];
			BOOL ok = [[NSFileManager defaultManager] removeItemAtPath:target error:nil];
			return ok ? 0 : 1;
		}

		mkdir("/var/mobile/tmp", 0700);
		chown("/var/mobile/tmp", MOBILE_UID, MOBILE_GID);
		int lockfd = open(LOCK_FILE, O_CREAT | O_RDWR | O_CLOEXEC, 0644);
		if (lockfd < 0 || flock(lockfd, LOCK_EX | LOCK_NB) != 0) {
			rsay("already recording (lock busy)");
			return 0;
		}

		rsay("main start pid=%d uid=%u euid=%u argc=%d", (int)getpid(), (unsigned)getuid(), (unsigned)geteuid(), argc);
		if (!session_up()) {
			close(lockfd);
			publish_state(0);
			return 1;
		}

		NSString *dir = find_recordings_dir();
		NSDateFormatter *df = [[NSDateFormatter alloc] init];
		df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
		df.dateFormat = @"yyyyMMdd_HHmmss";
		NSString *ts = [df stringFromDate:[NSDate date]];
		NSString *stem = [NSString stringWithFormat:@"录音_%@", ts];
		NSString *fname = [stem stringByAppendingString:@".wav"];
		NSString *asciiFinalPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"rec_%@.wav", ts]];
		NSString *finalPath = [dir stringByAppendingPathComponent:fname];
		id<HKAVSessionProto> curSess = av_shared_session();
		double sessRate = (curSess != nil && [curSess respondsToSelector:@selector(sampleRate)]) ? [curSess sampleRate] : 0.0;
		double altRate = (sessRate >= 8000.0 && sessRate <= 96000.0) ? sessRate : 44100.0;

		id kFmt = av_const("AVFormatIDKey") ?: @"AVFormatIDKey";
		id kSR = av_const("AVSampleRateKey") ?: @"AVSampleRateKey";
		id kCh = av_const("AVNumberOfChannelsKey") ?: @"AVNumberOfChannelsKey";
		id kBits = av_const("AVLinearPCMBitDepthKey") ?: @"AVLinearPCMBitDepthKey";
		id kFlt = av_const("AVLinearPCMIsFloatKey") ?: @"AVLinearPCMIsFloatKey";
		id kBE = av_const("AVLinearPCMIsBigEndianKey") ?: @"AVLinearPCMIsBigEndianKey";
		id kNI = av_const("AVLinearPCMIsNonInterleaved") ?: @"AVLinearPCMIsNonInterleaved";
		id kBR = av_const("AVEncoderBitRateKey") ?: @"AVEncoderBitRateKey";

		NSString *wavRecPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"rec_%@.wav", ts]];
		NSString *wavTmpPath = [NSString stringWithFormat:@"/var/mobile/tmp/rec_%@.wav", ts];
		NSString *m4aRecPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"rec_%@.m4a", ts]];
		NSString *cafRecPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"rec_%@.caf", ts]];

		NSArray<NSDictionary *> *attempts = @[
			@{ @"tag": @"wav48_rec", @"path": wavRecPath, @"ext": @".wav", @"settings": @{
				kFmt: @((uint32_t)'lpcm'), kSR: @(REC_SAMPLE_RATE), kCh: @(1), kBits: @(16),
				kFlt: @NO, kBE: @NO, kNI: @NO } },
			@{ @"tag": @"wav48_tmp", @"path": wavTmpPath, @"ext": @".wav", @"settings": @{
				kFmt: @((uint32_t)'lpcm'), kSR: @(REC_SAMPLE_RATE), kCh: @(1), kBits: @(16),
				kFlt: @NO, kBE: @NO, kNI: @NO } },
			@{ @"tag": @"wav_alt_rate", @"path": wavTmpPath, @"ext": @".wav", @"settings": @{
				kFmt: @((uint32_t)'lpcm'), kSR: @(altRate), kCh: @(1), kBits: @(16),
				kFlt: @NO, kBE: @NO } },
			@{ @"tag": @"m4a_aac", @"path": m4aRecPath, @"ext": @".m4a", @"settings": @{
				kFmt: @((uint32_t)'aac '), kSR: @(altRate), kCh: @(1), kBR: @(64000) } },
			@{ @"tag": @"caf_native", @"path": cafRecPath, @"ext": @".caf", @"settings": @{} },
		];

		Class recCls = NSClassFromString(@"AVAudioRecorder");
		NSError *err = nil;
		id<HKAVRecorderProto> recorder = nil;
		NSString *partPath = nil;
		NSString *chosenExt = @".wav";
		for (NSDictionary *at in attempts) {
			NSString *p = at[@"path"];
			NSString *tag = at[@"tag"];
			NSDictionary *st = at[@"settings"];
			unlink(p.UTF8String);
			err = nil;
			NSURL *u = [NSURL fileURLWithPath:p];
			id<HKAVRecorderProto> r = recCls ? [(id<HKAVRecorderProto>)[recCls alloc] initWithURL:u settings:st error:&err] : nil;
			if (r != nil) {
				BOOL prep = [r prepareToRecord];
				if (prep && [r recordForDuration:REC_MAX_SECONDS]) {
					rsay("OK attempt=%s path=%s sr=%.0f", tag.UTF8String, p.UTF8String, altRate);
					recorder = r;
					partPath = p;
					chosenExt = at[@"ext"];
					finalPath = [dir stringByAppendingPathComponent:[stem stringByAppendingString:chosenExt]];
					asciiFinalPath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"rec_%@%@", ts, chosenExt]];
					break;
				}
				rsay("attempt=%s init OK but start failed (prep=%d)", tag.UTF8String, prep ? 1 : 0);
				[r stop];
				unlink(p.UTF8String);
			} else {
				rsay("attempt=%s init failed: %s", tag.UTF8String, err.description.UTF8String ?: "?");
				unlink(p.UTF8String);
			}
		}
		if (recorder == nil) {
			rsay("all AVAudioRecorder attempts failed");
			if (curSess != nil) {
				log_audio_diag(curSess);
			}
			id<HKAVSessionProto> s0 = av_shared_session();
			if (s0 != nil) {
				NSError *derr = nil;
				(void)[s0 setActive:NO error:&derr];
			}
			close(lockfd);
			publish_state(0);
			return 1;
		}

		/* Stop cleanly if an incoming call interrupts AVAudioSession (voice_wanted takes ADSP graph). */
		id intObs = [[NSNotificationCenter defaultCenter] addObserverForName:@"AVAudioSessionInterruptionNotification"
		                                                              object:nil
		                                                               queue:nil
		                                                          usingBlock:^(NSNotification *note) {
			NSNumber *t = note.userInfo[@"AVAudioSessionInterruptionTypeKey"];
			if (t != nil && [t unsignedIntegerValue] == 1) { /* Began */
				g_stop = 1;
			}
		}];

		signal(SIGTERM, SIG_IGN);
		signal(SIGINT, SIG_IGN);
		dispatch_source_t sigterm = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0,
		    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
		dispatch_source_t sigint = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0,
		    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
		dispatch_source_set_event_handler(sigterm, ^{ g_stop = 1; });
		dispatch_source_set_event_handler(sigint, ^{ g_stop = 1; });
		dispatch_resume(sigterm);
		dispatch_resume(sigint);

		write_pid_files(finalPath.UTF8String);
		publish_state(1);
		rsay("STARTED %s (pid=%d)", finalPath.UTF8String, (int)getpid());

		int spaceTick = 0;
		while (!g_stop) {
			if (![recorder isRecording]) {
				rsay("isRecording became NO unexpectedly");
				break;
			}
			if (++spaceTick >= 50) { /* every 5 s: stop safely if free space < 500 MiB */
				spaceTick = 0;
				NSDictionary *fsa = [[NSFileManager defaultManager] attributesOfFileSystemForPath:dir error:nil];
				NSNumber *freeB = fsa[NSFileSystemFreeSize];
				if (freeB != nil && [freeB unsignedLongLongValue] < 500ULL * 1048576ULL) {
					rsay("low free space (<500 MiB), stopping gracefully");
					break;
				}
			}
			usleep(100000);
		}

		[recorder stop];
		/* Wait briefly for AVAudioRecorder to finalize RIFF header */
		for (int i = 0; i < 10; i++) {
			if (![recorder isRecording]) {
				break;
			}
			usleep(50000);
		}
		if (intObs != nil) {
			[[NSNotificationCenter defaultCenter] removeObserver:intObs];
		}
		chmod(partPath.UTF8String, 0644);
		chown(partPath.UTF8String, MOBILE_UID, MOBILE_GID);
		NSString *savedPath = finalPath;
		if (rename(partPath.UTF8String, finalPath.UTF8String) != 0) {
			int rerr = errno;
			rsay("rename to %s failed (%d); trying ASCII %s", finalPath.UTF8String, rerr, asciiFinalPath.UTF8String);
			if (rename(partPath.UTF8String, asciiFinalPath.UTF8String) == 0) {
				savedPath = asciiFinalPath;
			} else if (rerr == EXDEV || errno == EXDEV) {
				NSFileManager *fm = [NSFileManager defaultManager];
				[fm removeItemAtPath:finalPath error:nil];
				if ([fm copyItemAtPath:partPath toPath:finalPath error:nil]) {
					[fm removeItemAtPath:partPath error:nil];
					savedPath = finalPath;
				} else if ([fm copyItemAtPath:partPath toPath:asciiFinalPath error:nil]) {
					[fm removeItemAtPath:partPath error:nil];
					savedPath = asciiFinalPath;
				} else {
					savedPath = partPath;
				}
			} else {
				savedPath = partPath;
			}
		}
		chmod(savedPath.UTF8String, 0644);
		chown(savedPath.UTF8String, MOBILE_UID, MOBILE_GID);

		struct stat st;
		unsigned long long bytes = (stat(savedPath.UTF8String, &st) == 0) ? (unsigned long long)st.st_size : 0;
		rsay("SAVED %s (%llu bytes)", savedPath.UTF8String, bytes);

		/* Deactivate session gracefully */
		id<HKAVSessionProto> session = av_shared_session();
		if (session != nil) {
			NSError *derr = nil;
			(void)[session setActive:NO error:&derr];
		}

		clear_pid_files();
		publish_state(0);
		dispatch_source_cancel(sigterm);
		dispatch_source_cancel(sigint);
		flock(lockfd, LOCK_UN);
		close(lockfd);
		return 0;
	}
}
