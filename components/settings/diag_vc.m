/*
 * diag_vc.m -- On-device Diagnostics & Log Collector UI (0 PrivateFrameworks).
 *
 * Invokes setuid-root /hakios/bin/hakios-diag to collect Fingerprint (gfus_summary/qtee_sm8850),
 * Infrared (/dev/hakios-ir probe + dmesg), 2FA (redwood_anisetted /health), AWDL & CarPlay status,
 * with 1-tap Copy to Clipboard and iOS Share Sheet export.
 *
 * Copyright (c) 2026 Hyper-IOS contributors. MIT License.
 */
#import "diag_vc.h"
#import "freeform_shared.h"

#include <errno.h>
#include <notify.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

@implementation HKDiagController {
	BOOL _zh;
	BOOL _loadedOnce;
	NSArray<UIButton *> *_catBtns;
	NSArray<NSString *> *_catKeys;
	NSInteger _selectedCat;
	NSString *_initialCategory;
	UILabel *_hintLabel;
	UITextView *_textView;
	UIButton *_refreshBtn;
	UIButton *_reprobeFpBtn;
	UIStackView *_ffBar;
	NSArray<UIButton *> *_ffBtns;
	NSString *_lastOutput;
	NSURL *_lastExportFileURL;
	BOOL _lastWasFull;
	NSInteger _requestSeq;
}

- (instancetype)initWithChinese:(BOOL)zh
{
	return [self initWithChinese:zh initialCategory:nil];
}

- (instancetype)initWithChinese:(BOOL)zh initialCategory:(NSString *)catKey
{
	self = [super initWithNibName:nil bundle:nil];
	if (self) {
		_zh = zh;
		_lastOutput = @"";
		_initialCategory = [catKey copy];
		self.title = zh ? @"诊断与日志" : @"Diagnostics & Logs";
	}
	return self;
}

- (NSString *)t:(NSString *)zh en:(NSString *)en
{
	return _zh ? zh : en;
}

- (void)viewDidLoad
{
	[super viewDidLoad];
	self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

	UIStackView *root = [UIStackView new];
	root.axis = UILayoutConstraintAxisVertical;
	root.spacing = 12;
	root.translatesAutoresizingMaskIntoConstraints = NO;
	[self.view addSubview:root];

	[NSLayoutConstraint activateConstraints:@[
		[root.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:12],
		[root.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
		[root.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
		[root.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
	]];

	_catKeys = @[ @"full", @"all", @"wifi", @"bt", @"perf", @"freeform", @"carplay", @"fp", @"ir", @"net" ];
	NSArray<NSString *> *catTitles = @[
		[self t:@"完整日志" en:@"Full"],
		[self t:@"摘要" en:@"Summary"],
		[self t:@"Wi-Fi" en:@"Wi-Fi"],
		[self t:@"蓝牙耳机" en:@"BT/Audio"],
		[self t:@"性能卡顿" en:@"Perf/GPU"],
		[self t:@"小窗交互" en:@"Freeform"],
		[self t:@"CarPlay/隔空" en:@"CarPlay"],
		[self t:@"指纹" en:@"FP"],
		[self t:@"红外" en:@"IR"],
		[self t:@"2FA/商店" en:@"2FA/Store"],
	];
	_selectedCat = 0;
	if (_initialCategory.length > 0) {
		NSUInteger idx = [_catKeys indexOfObject:_initialCategory];
		if (idx != NSNotFound) {
			_selectedCat = (NSInteger)idx;
		}
	}

	/* r90: 2 x 5 flat grid (no horizontal scrolling) so all 10 modules stay visible at once */
	UIStackView *grid = [UIStackView new];
	grid.axis = UILayoutConstraintAxisVertical;
	grid.spacing = 6;
	UIStackView *gridRow1 = [UIStackView new];
	UIStackView *gridRow2 = [UIStackView new];
	for (UIStackView *r in @[ gridRow1, gridRow2 ]) {
		r.axis = UILayoutConstraintAxisHorizontal;
		r.distribution = UIStackViewDistributionFillEqually;
		r.spacing = 6;
		[grid addArrangedSubview:r];
	}
	NSMutableArray<UIButton *> *btns = [NSMutableArray arrayWithCapacity:catTitles.count];
	for (NSUInteger i = 0; i < catTitles.count; i++) {
		UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
		b.tag = (NSInteger)i;
		[b setTitle:catTitles[i] forState:UIControlStateNormal];
		b.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
		b.titleLabel.adjustsFontSizeToFitWidth = YES;
		b.titleLabel.minimumScaleFactor = 0.78;
		b.layer.cornerRadius = 10;
		b.contentEdgeInsets = UIEdgeInsetsMake(0, 4, 0, 4);
		[b.heightAnchor constraintEqualToConstant:32].active = YES;
		[b addTarget:self action:@selector(onSelectCategory:) forControlEvents:UIControlEventTouchUpInside];
		[(i < 5 ? gridRow1 : gridRow2) addArrangedSubview:b];
		[btns addObject:b];
	}
	_catBtns = btns;
	[self updateCategoryPills];
	[root addArrangedSubview:grid];

	UIStackView *btnRow = [UIStackView new];
	btnRow.axis = UILayoutConstraintAxisHorizontal;
	btnRow.distribution = UIStackViewDistributionFillEqually;
	btnRow.spacing = 8;

	_refreshBtn = [self makeBtn:[self t:@"重新采集" en:@"Refresh"] color:UIColor.systemBlueColor action:@selector(onRefresh)];
	UIButton *copyBtn = [self makeBtn:[self t:@"一键复制" en:@"Copy"] color:UIColor.systemGreenColor action:@selector(onCopy)];
	UIButton *shareBtn = [self makeBtn:[self t:@"分享导出" en:@"Share"] color:UIColor.systemIndigoColor action:@selector(onShare)];
	[btnRow addArrangedSubview:_refreshBtn];
	[btnRow addArrangedSubview:copyBtn];
	[btnRow addArrangedSubview:shareBtn];
	[root addArrangedSubview:btnRow];

	_reprobeFpBtn = [self makeBtn:[self t:@"重测指纹" en:@"Reprobe FP"] color:UIColor.systemOrangeColor action:@selector(onReprobeFP)];
	_reprobeFpBtn.hidden = YES;
	[root addArrangedSubview:_reprobeFpBtn];

	/* r90: Freeform category toolbar (same slot as Reprobe FP): probe / demo / reset */
	_ffBar = [UIStackView new];
	_ffBar.axis = UILayoutConstraintAxisHorizontal;
	_ffBar.distribution = UIStackViewDistributionFillEqually;
	_ffBar.spacing = 8;
	UIButton *ffProbe = [self makeBtn:[self t:@"运行探针" en:@"Run Probe"] color:UIColor.systemBlueColor action:@selector(onFFProbe)];
	UIButton *ffDemo = [self makeBtn:[self t:@"测试小窗" en:@"Test Window"] color:UIColor.systemTealColor action:@selector(onFFDemo)];
	UIButton *ffReset = [self makeBtn:[self t:@"重置小窗" en:@"Reset"] color:UIColor.systemOrangeColor action:@selector(onFFReset)];
	[_ffBar addArrangedSubview:ffProbe];
	[_ffBar addArrangedSubview:ffDemo];
	[_ffBar addArrangedSubview:ffReset];
	_ffBtns = @[ ffProbe, ffDemo, ffReset ];
	_ffBar.hidden = YES;
	[root addArrangedSubview:_ffBar];

	_hintLabel = [UILabel new];
	_hintLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
	_hintLabel.textColor = UIColor.secondaryLabelColor;
	_hintLabel.numberOfLines = 0;
	_hintLabel.text = [self t:@"默认直接读取完整内核日志（与 boot_b 离线日志一致）；上方 10 个模块一屏直达，「小窗交互」可运行探针、测试小窗或重置。"
	                       en:@"Opens the full boot log by default; all 10 modules are one tap away above (Freeform adds probe / test / reset)."];
	[root addArrangedSubview:_hintLabel];

	_textView = [UITextView new];
	_textView.editable = NO;
	_textView.selectable = YES;
	_textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
	_textView.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
	_textView.textColor = UIColor.labelColor;
	_textView.layer.cornerRadius = 14;
	_textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
	_textView.text = [self t:@"正在采集诊断信息..." en:@"Collecting diagnostics..."];
	[root addArrangedSubview:_textView];
}

- (void)viewDidAppear:(BOOL)animated
{
	[super viewDidAppear:animated];
	if (!_loadedOnce) {
		_loadedOnce = YES;
		[self onRefresh];
	}
}

- (UIButton *)makeBtn:(NSString *)title color:(UIColor *)bg action:(SEL)sel
{
	UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
	[b setTitle:title forState:UIControlStateNormal];
	[b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
	b.titleLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightSemibold];
	b.backgroundColor = bg;
	b.layer.cornerRadius = 11;
	[b.heightAnchor constraintEqualToConstant:40].active = YES;
	[b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
	return b;
}

- (void)updateCategoryPills
{
	for (NSUInteger i = 0; i < _catBtns.count; i++) {
		UIButton *b = _catBtns[i];
		BOOL sel = ((NSInteger)i == _selectedCat);
		b.backgroundColor = sel ? UIColor.systemBlueColor : UIColor.secondarySystemGroupedBackgroundColor;
		[b setTitleColor:(sel ? UIColor.whiteColor : UIColor.labelColor) forState:UIControlStateNormal];
	}
}

- (void)setCategoryButtonsEnabled:(BOOL)enabled
{
	for (UIButton *b in _catBtns) {
		b.enabled = enabled;
	}
	for (UIButton *b in _ffBtns) {
		b.enabled = enabled;
	}
}

- (void)onSelectCategory:(UIButton *)sender
{
	_selectedCat = sender.tag;
	[self updateCategoryPills];
	[self onRefresh];
}

- (NSString *)sectionArg
{
	if (_selectedCat >= 0 && (NSUInteger)_selectedCat < _catKeys.count) {
		return _catKeys[(NSUInteger)_selectedCat];
	}
	return @"full";
}

- (void)onRefresh
{
	NSString *sec = [self sectionArg];
	BOOL isFull = [sec isEqualToString:@"full"];
	BOOL isFP = [sec isEqualToString:@"fp"];
	BOOL isFF = [sec isEqualToString:@"freeform"];
	_reprobeFpBtn.hidden = !isFP;
	_ffBar.hidden = !isFF;
	_refreshBtn.enabled = NO;
	_reprobeFpBtn.enabled = NO;
	[self setCategoryButtonsEnabled:NO];
	for (UIButton *b in _ffBtns) {
		b.enabled = NO;
	}
	NSInteger seq = ++_requestSeq;
	_textView.text = isFull
		? [self t:@"正在读取完整内核日志 (kern.hakios.boot_log)..." en:@"Reading full boot log (kern.hakios.boot_log)..."]
		: [self t:@"正在运行 /hakios/bin/hakios-diag..." en:@"Running /hakios/bin/hakios-diag..."];

	__weak typeof(self) ws = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSURL *fullURL = nil;
		NSString *out = [self runDiagWithSection:sec fullFileURL:&fullURL];
		dispatch_async(dispatch_get_main_queue(), ^{
			typeof(self) s = ws;
			if (!s || seq != s->_requestSeq) return;
			s->_refreshBtn.enabled = YES;
			s->_reprobeFpBtn.enabled = YES;
			[s setCategoryButtonsEnabled:YES];
			for (UIButton *b in s->_ffBtns) {
				b.enabled = YES;
			}
			s->_lastWasFull = isFull;
			s->_lastExportFileURL = fullURL;
			s->_lastOutput = out ?: @"";
			s->_textView.text = s->_lastOutput;
			if (isFull && fullURL) {
				NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:fullURL.path error:nil];
				unsigned long long fsz = [attr fileSize];
				s->_hintLabel.text = [NSString stringWithFormat:@"%@",
					[s t:[NSString stringWithFormat:@"完整日志共 %.1f KB（%s；预览末尾 64 KB 防卡顿），点「一键复制」或「分享导出」获取完整 .txt。", fsz / 1024.0, fullURL.lastPathComponent.UTF8String ?: ""]
					  en:[NSString stringWithFormat:@"Full log is %.1f KB (%s; showing last 64 KB). Tap Copy or Share for the complete .txt.", fsz / 1024.0, fullURL.lastPathComponent.UTF8String ?: ""]]];
				s->_hintLabel.textColor = UIColor.secondaryLabelColor;
			} else {
				s->_hintLabel.text = isFF
				    ? [s t:@"小窗诊断：上方按钮可运行探针 / 测试小窗 / 重置；下方为配置、探针与运行日志汇总。"
				          en:@"Freeform diagnostics: run probe / test window / reset above; prefs, probe report and runtime log are collected below."]
				    : [s t:@"点上方 2×5 网格可按模块精准导出（Wi-Fi/蓝牙/性能/小窗/CarPlay/指纹/红外/2FA），点击「分享导出」生成对应分类 .txt。"
				          en:@"Tap any of the 10 modules above to export focused logs (Wi-Fi/BT/Perf/Freeform/CarPlay/FP/IR/2FA). Tap Share for a timestamped .txt."];
				s->_hintLabel.textColor = UIColor.secondaryLabelColor;
			}
		});
	});
}

- (void)onFFProbe
{
	if (_ffBar.hidden) {
		return;
	}
	[self setCategoryButtonsEnabled:NO];  /* M3: prevent double taps while the probe runs */
	notify_post(HK_FREEFORM_NOTIFY_PROBE);
	_hintLabel.text = [self t:@"已请求运行小窗运行时探针（约 0.8 秒后自动刷新）…" en:@"Freeform runtime probe requested (auto-refresh in ~0.8 s)…"];
	_hintLabel.textColor = UIColor.secondaryLabelColor;
	__weak typeof(self) ws = self;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		typeof(self) s = ws;
		if (s && [[s sectionArg] isEqualToString:@"freeform"]) {
			[s onRefresh];
		} else if (s) {
			[s setCategoryButtonsEnabled:YES];
		}
	});
}

- (void)onFFDemo
{
	notify_post(HK_FREEFORM_NOTIFY_DEMO);
	_hintLabel.text = [self t:@"已请求呼出测试小窗。" en:@"Test floating window requested."];
	_hintLabel.textColor = UIColor.secondaryLabelColor;
}

- (void)onFFReset
{
	notify_post(HK_FREEFORM_NOTIFY_RESET);
	_hintLabel.text = [self t:@"已请求关闭全部小窗并重置位置（设置可在「小窗」页恢复默认）。" en:@"Dismiss-all & reset geometry requested."];
	_hintLabel.textColor = UIColor.secondaryLabelColor;
}

- (void)onReprobeFP
{
	_refreshBtn.enabled = NO;
	_reprobeFpBtn.enabled = NO;
	[self setCategoryButtonsEnabled:NO];
	NSInteger seq = ++_requestSeq;
	_hintLabel.text = [self t:@"正在重测指纹（约 3~5 秒）…" en:@"Reprobing fingerprint (~3–5 s)..."];
	_hintLabel.textColor = UIColor.secondaryLabelColor;
	_textView.text = [self t:@"正在重测指纹（约 3~5 秒）…" en:@"Reprobing fingerprint (~3–5 s)..."];

	__weak typeof(self) ws = self;
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		NSURL *exportURL = nil;
		int exitCode = -1;
		const char *bin = "/hakios/bin/hakios-diag";
		char *argv_reprobe[] = { (char *)bin, "--gfus-reprobe", NULL };
		NSString *out = [self runDiagWithArgv:argv_reprobe
		                           filePrefix:@"hyper-ios-diag-fp-reprobe"
		                             maxBytes:(512 * 1024)
		                               isFull:NO
		                          fullFileURL:&exportURL
		                             exitCode:&exitCode];
		BOOL failed = (exitCode != 0) || (out == nil) || ([out rangeOfString:@"FAILED: errno="].location != NSNotFound);
		dispatch_async(dispatch_get_main_queue(), ^{
			typeof(self) s = ws;
			if (!s || seq != s->_requestSeq) return;
			s->_refreshBtn.enabled = YES;
			s->_reprobeFpBtn.enabled = YES;
			[s setCategoryButtonsEnabled:YES];
			s->_lastWasFull = NO;
			s->_lastExportFileURL = exportURL;
			s->_lastOutput = out ?: @"";
			s->_textView.text = s->_lastOutput;
			if (failed) {
				s->_hintLabel.text = [NSString stringWithFormat:
				    [s t:@"指纹重测失败（exit=%d），请查看上方报错并导出日志。"
				      en:@"FP reprobe FAILED (exit=%d). Check errors above and export log."], exitCode];
				s->_hintLabel.textColor = UIColor.systemRedColor;
			} else {
				s->_hintLabel.text = [s t:@"指纹重测完成（TA 已安全卸载断电）；可直接点「一键复制」或「分享导出」。"
				                       en:@"FP reprobe finished (TA unloaded & powered off). Tap Copy or Share to export."];
				s->_hintLabel.textColor = UIColor.secondaryLabelColor;
			}
		});
	});
}

- (NSString *)runDiagWithSection:(NSString *)sec fullFileURL:(NSURL *__autoreleasing *)fullURLOut
{
	const char *bin = "/hakios/bin/hakios-diag";
	BOOL isFull = [sec isEqualToString:@"full"];
	char secBuf[16];
	strlcpy(secBuf, sec.UTF8String, sizeof(secBuf));
	char *argv_norm[] = { (char *)bin, "--section", secBuf, "--to-console", NULL };
	char *argv_full[] = { (char *)bin, "--section", secBuf, NULL };
	NSString *prefix = isFull
		? @"hyper-ios-full-boot"
		: [NSString stringWithFormat:@"hyper-ios-diag-%@", sec ?: @"all"];
	return [self runDiagWithArgv:(isFull ? argv_full : argv_norm)
	                  filePrefix:prefix
	                    maxBytes:(isFull ? (2 * 1024 * 1024) : (512 * 1024))
	                      isFull:isFull
	                 fullFileURL:fullURLOut
	                    exitCode:NULL];
}

- (NSString *)runDiagWithArgv:(char *const *)argv
                   filePrefix:(NSString *)filePrefix
                     maxBytes:(NSUInteger)maxBytes
                       isFull:(BOOL)isFull
                  fullFileURL:(NSURL *__autoreleasing *)fullURLOut
                     exitCode:(int *)exitCodeOut
{
	if (exitCodeOut) {
		*exitCodeOut = -1;
	}
	const char *bin = "/hakios/bin/hakios-diag";
	if (access(bin, X_OK) != 0) {
		return [NSString stringWithFormat:@"Error: %s not found or not executable (errno=%d)", bin, errno];
	}
	int pfd[2];
	if (pipe(pfd) != 0) {
		return [NSString stringWithFormat:@"Error: pipe() failed (%d)", errno];
	}

	posix_spawn_file_actions_t fa;
	posix_spawn_file_actions_init(&fa);
	posix_spawn_file_actions_addclose(&fa, pfd[0]);
	posix_spawn_file_actions_adddup2(&fa, pfd[1], STDOUT_FILENO);
	posix_spawn_file_actions_adddup2(&fa, pfd[1], STDERR_FILENO);
	posix_spawn_file_actions_addclose(&fa, pfd[1]);

	pid_t pid = 0;
	int rc = posix_spawn(&pid, bin, &fa, NULL, argv, environ);
	posix_spawn_file_actions_destroy(&fa);
	close(pfd[1]);
	if (rc != 0) {
		close(pfd[0]);
		return [NSString stringWithFormat:@"Error: posix_spawn(%s) failed (%d)", bin, rc];
	}

	NSMutableData *data = [NSMutableData data];
	char chunk[8192];
	struct pollfd pf = { .fd = pfd[0], .events = POLLIN };
	while (data.length < maxBytes && poll(&pf, 1, 15000) > 0) {
		ssize_t n = read(pfd[0], chunk, sizeof(chunk));
		if (n <= 0) {
			break;
		}
		[data appendBytes:chunk length:(NSUInteger)n];
	}
	close(pfd[0]);
	int st = 0;
	(void)waitpid(pid, &st, 0);
	if (exitCodeOut) {
		*exitCodeOut = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
	}

	if (data.length > 0) {
		/* Thread-safe local NSDateFormatter (runDiagWithArgv: runs on a global concurrent queue). */
		NSDateFormatter *df = [NSDateFormatter new];
		df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
		df.timeZone = [NSTimeZone localTimeZone];
		df.dateFormat = @"yyyyMMdd-HHmmss";
		NSString *ts = [df stringFromDate:[NSDate date]] ?: @"00000000-000000";
		NSString *fname = [NSString stringWithFormat:@"%@-%@.txt", filePrefix ?: @"hyper-ios-diag", ts];
		NSString *tmpDir = NSTemporaryDirectory();
		NSString *path = [tmpDir stringByAppendingPathComponent:fname];
		if ([data writeToFile:path atomically:YES] && fullURLOut) {
			*fullURLOut = [NSURL fileURLWithPath:path];
		}
		/* Prune stale temporary exports (>300 s old and beyond newest 3) so in-flight Share Sheet / AirDrop transfers stay safe. */
		NSFileManager *fm = [NSFileManager defaultManager];
		NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:tmpDir error:nil];
		NSMutableArray<NSDictionary *> *oldFiles = [NSMutableArray array];
		NSDate *nowDate = [NSDate date];
		for (NSString *name in entries) {
			if (!([name hasPrefix:@"hyper-ios-full-boot"] || [name hasPrefix:@"hyper-ios-diag-"]) || ![name hasSuffix:@".txt"]) {
				continue;
			}
			NSString *fp = [tmpDir stringByAppendingPathComponent:name];
			if ([fp isEqualToString:path]) {
				continue;
			}
			NSDictionary *attrs = [fm attributesOfItemAtPath:fp error:nil];
			NSDate *mt = attrs[NSFileModificationDate] ?: [NSDate distantPast];
			[oldFiles addObject:@{ @"path": fp, @"mtime": mt }];
		}
		[oldFiles sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
			return [b[@"mtime"] compare:a[@"mtime"]];
		}];
		for (NSUInteger idx = 3; idx < oldFiles.count; idx++) {
			NSDate *mt = oldFiles[idx][@"mtime"];
			if ([nowDate timeIntervalSinceDate:mt] > 300.0) {
				[fm removeItemAtPath:oldFiles[idx][@"path"] error:nil];
			}
		}
	}

	if (isFull && data.length > 0) {
		NSUInteger previewLen = 64 * 1024;
		if (data.length > previewLen) {
			NSData *tail = [data subdataWithRange:NSMakeRange(data.length - previewLen, previewLen)];
			NSString *tailStr = [[NSString alloc] initWithData:tail encoding:NSUTF8StringEncoding]
				?: [[NSString alloc] initWithData:tail encoding:NSISOLatin1StringEncoding];
			return [NSString stringWithFormat:@"[... 共 %lu 字节，以下显示末尾 64 KB；点「分享导出」导出完整带时间戳 .txt ...]\n%@",
				(unsigned long)data.length, tailStr ?: @""];
		}
	}

	NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
	if (!text) {
		text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
	}
	return text.length ? text : @"(no output)";
}

- (void)onCopy
{
	if (_lastWasFull && _lastExportFileURL) {
		NSData *d = [NSData dataWithContentsOfURL:_lastExportFileURL];
		if (d.length > 0) {
			NSString *full = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]
				?: [[NSString alloc] initWithData:d encoding:NSISOLatin1StringEncoding];
			if (full.length > 0) {
				UIPasteboard.generalPasteboard.string = full;
				_hintLabel.text = [NSString stringWithFormat:@"✓ %@ (%lu %@)",
					[self t:@"已复制完整日志到剪贴板" en:@"Copied full log to clipboard"],
					(unsigned long)full.length,
					[self t:@"字符" en:@"chars"]];
				_hintLabel.textColor = UIColor.systemGreenColor;
				return;
			}
		}
	}
	if (_lastOutput.length == 0) {
		return;
	}
	UIPasteboard.generalPasteboard.string = _lastOutput;
	_hintLabel.text = [NSString stringWithFormat:@"✓ %@ (%lu %@)",
	                   [self t:@"已复制到剪贴板" en:@"Copied to clipboard"],
	                   (unsigned long)_lastOutput.length,
	                   [self t:@"字符" en:@"chars"]];
	_hintLabel.textColor = UIColor.systemGreenColor;
}

- (void)onShare
{
	NSArray *items = nil;
	if (_lastExportFileURL && [[NSFileManager defaultManager] fileExistsAtPath:_lastExportFileURL.path]) {
		items = @[ _lastExportFileURL ];
	} else if (_lastOutput.length > 0) {
		items = @[ _lastOutput ];
	} else {
		return;
	}
	UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:items
	                                                                  applicationActivities:nil];
	avc.popoverPresentationController.sourceView = self.view;
	avc.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 80, 1, 1);
	[self presentViewController:avc animated:YES completion:nil];
}

@end
