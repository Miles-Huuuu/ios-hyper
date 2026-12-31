/* SPDX-License-Identifier: MIT */
/*
 * recordings_vc.m -- Lists, records/stops, plays, shares, and deletes recordings saved
 * in Files > On My iPhone > Recordings (group.com.apple.FileProvider.LocalStorage).
 *
 * Uses runtime dlopen(AVFAudio) for AVAudioPlayer so Settings startup incurs zero cost.
 */
#import "recordings_vc.h"

#include <dlfcn.h>
#include <notify.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <signal.h>
#include <stdint.h>
#include <sys/stat.h>

#define DIR_HINT_FILE    @"/var/mobile/Library/Preferences/com.hakios.recordings.dir"
#define FALLBACK_DIR     @"/var/mobile/Containers/Shared/AppGroup/EAE98FEA-A6DD-467C-B443-7C0FB2D03B42/File Provider Storage/Recordings"
#define MEDIA_FALLBACK   @"/var/mobile/Media/Recordings"
#define APP_GROUP_ROOT   @"/var/mobile/Containers/Shared/AppGroup"
#define LOCAL_GROUP_ID   @"group.com.apple.FileProvider.LocalStorage"
#define PID_FILE         @"/var/mobile/tmp/hakios-rec.pid"
#define CUR_FILE         @"/var/mobile/tmp/hakios-rec.current"
#define TOGGLE_NOTIFY    "com.hakios.action.record.toggle"
#define STATE_NOTIFY     "com.hakios.action.record.state"
#define AVFAUDIO_PATH    "/System/Library/Frameworks/AVFAudio.framework/AVFAudio"
#define REC_LOG_FILE     @"/var/mobile/tmp/hakios-rec.log"

@protocol HKRecAVSessionProto <NSObject>
- (BOOL)setCategory:(id)category error:(NSError *__autoreleasing *)outError;
- (BOOL)setActive:(BOOL)active error:(NSError *__autoreleasing *)outError;
@end

@protocol HKRecAVPlayerProto <NSObject>
- (instancetype)initWithContentsOfURL:(NSURL *)url error:(NSError *__autoreleasing *)outError;
- (BOOL)play;
- (void)stop;
@end

@interface HKRecItem : NSObject
@property (nonatomic, copy) NSString *name, *path;
@property (nonatomic, strong) NSDate *mtime;
@property (nonatomic) unsigned long long bytes;
@property (nonatomic) double durationSec;
@end
@implementation HKRecItem
@end

static NSString *
recordings_dir_path(void)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	NSString *hint = [NSString stringWithContentsOfFile:DIR_HINT_FILE encoding:NSUTF8StringEncoding error:nil];
	if (hint.length > 0) {
		NSString *trimmed = [hint stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		BOOL isDir = NO;
		if (trimmed.length > 0 && [fm fileExistsAtPath:trimmed isDirectory:&isDir] && isDir) {
			return trimmed;
		}
	}
	for (NSString *name in [fm contentsOfDirectoryAtPath:APP_GROUP_ROOT error:nil]) {
		NSString *metaPath = [[APP_GROUP_ROOT stringByAppendingPathComponent:name]
		    stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
		NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:metaPath];
		if ([meta isKindOfClass:[NSDictionary class]] &&
		    [meta[@"MCMMetadataIdentifier"] isEqual:LOCAL_GROUP_ID]) {
			return [[[APP_GROUP_ROOT stringByAppendingPathComponent:name]
			    stringByAppendingPathComponent:@"File Provider Storage"]
			    stringByAppendingPathComponent:@"录音"];
		}
	}
	if ([fm fileExistsAtPath:FALLBACK_DIR]) {
		return FALLBACK_DIR;
	}
	if ([fm fileExistsAtPath:MEDIA_FALLBACK]) {
		return MEDIA_FALLBACK;
	}
	return FALLBACK_DIR;
}

static BOOL
is_recording_active(NSString **activePathOut)
{
	NSString *s = [NSString stringWithContentsOfFile:PID_FILE encoding:NSUTF8StringEncoding error:nil];
	pid_t pid = s ? (pid_t)[s intValue] : 0;
	if (pid > 1 && kill(pid, 0) == 0) {
		if (activePathOut) {
			*activePathOut = [[NSString stringWithContentsOfFile:CUR_FILE encoding:NSUTF8StringEncoding error:nil]
			    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
		}
		return YES;
	}
	if (activePathOut) {
		*activePathOut = nil;
	}
	return NO;
}

static double
wav_duration_seconds(NSString *path, unsigned long long bytes)
{
	if (![path.lowercaseString hasSuffix:@".wav"] || bytes <= 44) {
		return 0.0;
	}
	NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
	if (!fh) {
		return 0.0;
	}
	NSData *hdr = [fh readDataOfLength:44];
	[fh closeFile];
	if (hdr.length < 44) {
		return 0.0;
	}
	const uint8_t *b = (const uint8_t *)hdr.bytes;
	if (memcmp(b, "RIFF", 4) != 0 || memcmp(b + 8, "WAVE", 4) != 0) {
		return 0.0;
	}
	uint32_t byteRate = (uint32_t)b[28] | ((uint32_t)b[29] << 8) | ((uint32_t)b[30] << 16) | ((uint32_t)b[31] << 24);
	if (byteRate == 0) {
		return 0.0;
	}
	return (double)(bytes - 44) / (double)byteRate;
}

static NSString *
fmt_bytes(unsigned long long b)
{
	if (b >= 1048576ULL) {
		return [NSString stringWithFormat:@"%.1f MB", (double)b / 1048576.0];
	}
	if (b >= 1024ULL) {
		return [NSString stringWithFormat:@"%.0f KB", (double)b / 1024.0];
	}
	return [NSString stringWithFormat:@"%llu B", b];
}

static NSString *
fmt_duration(double sec)
{
	int s = (int)(sec + 0.5);
	return [NSString stringWithFormat:@"%02d:%02d", s / 60, s % 60];
}

@implementation HKRecordingsController {
	BOOL _zh;
	BOOL _recording;
	NSString *_activePath;
	NSString *_dirPath;
	NSArray<HKRecItem *> *_items;
	id<HKRecAVPlayerProto> _player;
	NSString *_playingPath;
	NSString *_diagTail;
	NSString *_diagFull;
	BOOL _diagCopied;
	int _stateToken;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	self = [super initWithStyle:UITableViewStyleInsetGrouped];
	if (self) {
		_zh = zh;
		_stateToken = NOTIFY_TOKEN_INVALID;
		self.title = zh ? @"录音文件" : @"Recordings";
	}
	return self;
}

- (void)dealloc
{
	[self stopPlayback];
	if (_stateToken != NOTIFY_TOKEN_INVALID) {
		notify_cancel(_stateToken);
		_stateToken = NOTIFY_TOKEN_INVALID;
	}
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
	    initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(reloadData)];
	__weak typeof(self) weakSelf = self;
	notify_register_dispatch(STATE_NOTIFY, &_stateToken, dispatch_get_main_queue(), ^(int token) {
		(void)token;
		[weakSelf reloadData];
	});
}

- (void)viewWillAppear:(BOOL)animated
{
	[super viewWillAppear:animated];
	[self reloadData];
}

- (void)viewWillDisappear:(BOOL)animated
{
	[super viewWillDisappear:animated];
	[self stopPlayback];
}

- (void)stopPlayback
{
	if (_player != nil) {
		[_player stop];
		_player = nil;
		_playingPath = nil;
	}
}

- (void)reloadData
{
	NSString *act = nil;
	_recording = is_recording_active(&act);
	_activePath = act;
	_dirPath = recordings_dir_path();

	NSFileManager *fm = [NSFileManager defaultManager];
	NSMutableArray<HKRecItem *> *list = [NSMutableArray array];
	for (NSString *name in [fm contentsOfDirectoryAtPath:_dirPath error:nil]) {
		NSString *low = name.lowercaseString;
		if (![low hasSuffix:@".wav"] && ![low hasSuffix:@".m4a"] && ![low hasSuffix:@".caf"]) {
			continue;
		}
		NSString *full = [_dirPath stringByAppendingPathComponent:name];
		NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
		if (attrs == nil) {
			continue;
		}
		HKRecItem *it = [HKRecItem new];
		it.name = name;
		it.path = full;
		it.mtime = attrs[NSFileModificationDate] ?: [NSDate distantPast];
		it.bytes = [attrs[NSFileSize] unsignedLongLongValue];
		it.durationSec = wav_duration_seconds(full, it.bytes);
		[list addObject:it];
	}
	[list sortUsingComparator:^NSComparisonResult(HKRecItem *a, HKRecItem *b) {
		return [b.mtime compare:a.mtime];
	}];
	_items = list;
	NSString *logTxt = [NSString stringWithContentsOfFile:REC_LOG_FILE encoding:NSUTF8StringEncoding error:nil];
	if (logTxt.length > 0) {
		_diagFull = logTxt.length > 65536 ? [logTxt substringFromIndex:logTxt.length - 65536] : logTxt;
		NSArray<NSString *> *all = [logTxt componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
		NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
		for (NSString *ln in all) {
			if (ln.length > 0) {
				[nonEmpty addObject:ln];
			}
		}
		NSUInteger keep = 12;
		NSUInteger start = nonEmpty.count > keep ? (nonEmpty.count - keep) : 0;
		_diagTail = [[nonEmpty subarrayWithRange:NSMakeRange(start, nonEmpty.count - start)] componentsJoinedByString:@"\n"];
	} else {
		_diagFull = nil;
		_diagTail = nil;
	}
	[self.tableView reloadData];
}

- (void)copyDiagLog
{
	NSString *txt = _diagFull.length > 0 ? _diagFull : _diagTail;
	if (txt.length == 0) {
		return;
	}
	[UIPasteboard generalPasteboard].string = txt;
	_diagCopied = YES;
	[self.tableView reloadData];
	__weak typeof(self) weakSelf = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
		__strong typeof(weakSelf) s = weakSelf;
		if (s) {
			s->_diagCopied = NO;
			[s.tableView reloadData];
		}
	});
}

- (void)toggleRecord
{
	notify_post(TOGGLE_NOTIFY);
	__weak typeof(self) weakSelf = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
		[weakSelf reloadData];
	});
}

- (void)togglePlayItem:(HKRecItem *)it
{
	if (_activePath != nil && [it.path isEqualToString:_activePath]) {
		return;
	}
	if (_playingPath != nil && [_playingPath isEqualToString:it.path]) {
		[self stopPlayback];
		[self.tableView reloadData];
		return;
	}
	[self stopPlayback];
	dlopen(AVFAUDIO_PATH, RTLD_NOW);
	Class sessCls = NSClassFromString(@"AVAudioSession");
	SEL ssel = sel_registerName("sharedInstance");
	id<HKRecAVSessionProto> sess = (sessCls != Nil && [sessCls respondsToSelector:ssel]) ?
	    ((id (*)(id, SEL))objc_msgSend)(sessCls, ssel) : nil;
	if (sess != nil) {
		void *fw = dlopen(AVFAUDIO_PATH, RTLD_NOW);
		__unsafe_unretained id *cat = fw ? (__unsafe_unretained id *)dlsym(fw, "AVAudioSessionCategoryPlayback") : NULL;
		NSError *err = nil;
		if (cat != NULL && *cat != nil) {
			(void)[sess setCategory:*cat error:&err];
		}
		(void)[sess setActive:YES error:&err];
	}
	Class plyCls = NSClassFromString(@"AVAudioPlayer");
	NSError *err = nil;
	NSURL *url = [NSURL fileURLWithPath:it.path];
	id<HKRecAVPlayerProto> ply = plyCls != Nil ? [(id<HKRecAVPlayerProto>)[plyCls alloc] initWithContentsOfURL:url error:&err] : nil;
	if (ply != nil && [ply play]) {
		_player = ply;
		_playingPath = it.path;
	} else {
		UIAlertController *ac = [UIAlertController alertControllerWithTitle:_zh ? @"无法播放" : @"Cannot play"
		                                                            message:err.description ?: it.name
		                                                     preferredStyle:UIAlertControllerStyleAlert];
		[ac addAction:[UIAlertAction actionWithTitle:_zh ? @"好" : @"OK" style:UIAlertActionStyleDefault handler:nil]];
		[self presentViewController:ac animated:YES completion:nil];
	}
	[self.tableView reloadData];
}

- (void)shareItem:(HKRecItem *)it fromView:(UIView *)view
{
	NSURL *url = [NSURL fileURLWithPath:it.path];
	UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
	vc.popoverPresentationController.sourceView = view ?: self.view;
	[self presentViewController:vc animated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
	(void)tableView;
	return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return 1;
	}
	return (NSInteger)(_items.count > 0 ? _items.count : 1);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 1) { return _zh ? @"已保存录音" : @"Saved Recordings"; }
	return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
	(void)tableView;
	if (section == 0) {
		return _zh ? @"文件位置：文件 App > 我的 iPhone > 录音。" : @"Location: Files > On My iPhone > 录音.";
	}
	return _items.count > 0 ? (_zh ? @"轻点播放/暂停，左滑删除或分享。" : @"Tap to play/pause, swipe left to share or delete.") : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
	(void)tableView;
	if (indexPath.section == 0) {
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		cell.textLabel.text = _recording ? (_zh ? @"停止录音" : @"Stop Recording") : (_zh ? @"开始录音" : @"Start Recording");
		cell.textLabel.textColor = _recording ? UIColor.systemRedColor : UIColor.systemBlueColor;
		cell.imageView.image = [UIImage systemImageNamed:_recording ? @"stop.circle.fill" : @"record.circle"];
		cell.imageView.tintColor = _recording ? UIColor.systemRedColor : UIColor.systemRedColor;
		return cell;
	}
	if (indexPath.section == 2) {
		if (indexPath.row == 1) {
			UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
			cell.textLabel.text = _diagCopied ? (_zh ? @"已复制完整日志" : @"Copied Full Log") : (_zh ? @"复制诊断日志" : @"Copy Diagnostics Log");
			cell.textLabel.textColor = _diagCopied ? UIColor.systemGreenColor : UIColor.systemBlueColor;
			cell.imageView.image = [UIImage systemImageNamed:_diagCopied ? @"checkmark.circle.fill" : @"doc.on.doc"];
			cell.imageView.tintColor = _diagCopied ? UIColor.systemGreenColor : UIColor.systemBlueColor;
			return cell;
		}
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		cell.textLabel.text = _diagTail.length > 0 ? _diagTail : (_zh ? @"暂无日志" : @"No log yet");
		cell.textLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
		cell.textLabel.textColor = UIColor.secondaryLabelColor;
		cell.textLabel.numberOfLines = 0;
		cell.selectionStyle = UITableViewCellSelectionStyleNone;
		return cell;
	}
	if (_items.count == 0) {
		UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
		cell.textLabel.text = _zh ? @"暂无录音文件" : @"No recordings yet";
		cell.textLabel.textColor = UIColor.secondaryLabelColor;
		cell.selectionStyle = UITableViewCellSelectionStyleNone;
		return cell;
	}
	HKRecItem *it = _items[(NSUInteger)indexPath.row];
	UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
	BOOL isActive = (_activePath != nil && [it.path isEqualToString:_activePath]);
	BOOL isPlaying = (_playingPath != nil && [it.path isEqualToString:_playingPath]);
	cell.textLabel.text = it.name;
	if (isActive) {
		cell.detailTextLabel.text = _zh ? @"正在录音中…" : @"Recording…";
		cell.detailTextLabel.textColor = UIColor.systemRedColor;
		cell.imageView.image = [UIImage systemImageNamed:@"waveform.circle.fill"];
		cell.imageView.tintColor = UIColor.systemRedColor;
	} else {
		NSDateFormatter *df = [NSDateFormatter new];
		df.dateFormat = @"MM-dd HH:mm";
		NSString *when = [df stringFromDate:it.mtime];
		cell.detailTextLabel.text = it.durationSec > 0 ?
		    [NSString stringWithFormat:@"%@ · %@ · %@", when, fmt_duration(it.durationSec), fmt_bytes(it.bytes)] :
		    [NSString stringWithFormat:@"%@ · %@", when, fmt_bytes(it.bytes)];
		cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
		cell.imageView.image = [UIImage systemImageNamed:isPlaying ? @"pause.circle.fill" : @"play.circle.fill"];
		cell.imageView.tintColor = UIColor.systemBlueColor;
	}
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section == 0) {
		[self toggleRecord];
		return;
	}
	if (indexPath.section == 2 && indexPath.row == 1) {
		[self copyDiagLog];
		return;
	}
	if (indexPath.section == 1 && _items.count > 0) {
		[self togglePlayItem:_items[(NSUInteger)indexPath.row]];
	}
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
{
	if (indexPath.section != 1 || _items.count == 0) {
		return nil;
	}
	HKRecItem *it = _items[(NSUInteger)indexPath.row];
	if (_activePath != nil && [it.path isEqualToString:_activePath]) {
		return nil;
	}
	__weak typeof(self) weakSelf = self;
	UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
	                                                                  title:_zh ? @"删除" : @"Delete"
	                                                                handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
		(void)a; (void)v;
		__strong typeof(weakSelf) s = weakSelf;
		if (s && [it.path isEqualToString:s->_playingPath]) {
			[s stopPlayback];
		}
		BOOL ok = [[NSFileManager defaultManager] removeItemAtPath:it.path error:nil];
		done(ok);
		[s reloadData];
	}];
	UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
	                                                                    title:_zh ? @"分享" : @"Share"
	                                                                  handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
		(void)a;
		[weakSelf shareItem:it fromView:v];
		done(YES);
	}];
	share.backgroundColor = UIColor.systemBlueColor;
	return [UISwipeActionsConfiguration configurationWithActions:@[del, share]];
}

@end
