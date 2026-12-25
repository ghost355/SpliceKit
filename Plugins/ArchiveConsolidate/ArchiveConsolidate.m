//
//  ArchiveConsolidate.m — SpliceKit native plugin
//
//  Splices ▸ Archive / Consolidate…
//  Exports active timeline FCPXML + Media folder:
//    - normal clips transcoded with handles (ProRes 422 Proxy/422/422 HQ or H.264 CRF 18)
//    - audio AAC 320k or PCM 24-bit
//    - alpha sources / stills / Titles / GFX copied whole
//    - transition handles already included + configured handles
//

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>

#pragma mark - Helpers / logging

static NSString *ACLogPath(void) {
    static NSString *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/ArchiveConsolidate"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        p = [dir stringByAppendingPathComponent:@"archive.log"];
    });
    return p;
}
static void ACLog(NSString *fmt, ...) {
    @autoreleasepool {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), msg ?: @""];
        FILE *f = fopen(ACLogPath().fileSystemRepresentation, "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    }
}

static id ACMsg(id o, const char *sel) {
    if (!o) return nil;
    SEL s = sel_registerName(sel);
    if (![o respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, s);
}
static NSString *ACStr(id o, NSUInteger maxLen) {
    if (!o) return nil;
    NSString *s = [o isKindOfClass:[NSString class]] ? (NSString *)o : [o description];
    if (maxLen && s.length > maxLen) s = [s substringToIndex:maxLen];
    return s ?: @"";
}
static NSString *ACPluginDir(void) {
    Dl_info info;
    if (dladdr((void *)&ACPluginDir, &info) && info.dli_fname) {
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.archive-consolidate"];
}
static NSString *ACHelperPath(void) {
    for (NSString *d in @[ ACPluginDir(),
                           [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.archive-consolidate"],
                           [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/com.pavel.archive-consolidate"] ]) {
        NSString *p = [d stringByAppendingPathComponent:@"archive_consolidate.py"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    }
    return nil;
}
static NSString *ACPythonPath(void) {
    for (NSString *p in @[ @"/opt/homebrew/bin/python3", @"/usr/local/bin/python3", @"/usr/bin/python3" ]) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    }
    return nil;
}
static NSString *ACSanitize(NSString *raw) {
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:*?\"<>|"];
    NSString *n = [[(raw ?: @"Timeline") componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    n = [n stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return n.length ? n : @"Timeline";
}

static id ACSequence(id *outTimeline) {
    id (*getTL)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
    id tl = getTL ? getTL() : nil;
    id seq = ACMsg(tl, "sequence");
    if (outTimeline) *outTimeline = tl;
    return seq;
}

#pragma mark - FCPXML export (active timeline)

static NSDictionary *ACExportActiveFCPXML(NSString *outPath) {
    __block NSDictionary *result = nil;
    void (^work)(void) = ^{
        @try {
            id tl = nil;
            id seq = ACSequence(&tl);
            if (!seq) { result = @{@"error": @"No active timeline in Final Cut Pro."}; return; }
            Class ffLibrary = objc_getClass("FFLibrary");
            id eventClip = nil;
            SEL eventClipSel = NSSelectorFromString(@"eventClipForSequence:");
            if (ffLibrary && [(id)ffLibrary respondsToSelector:eventClipSel]) {
                eventClip = ((id (*)(id, SEL, id))objc_msgSend)((id)ffLibrary, eventClipSel, seq);
            }
            if (!eventClip) eventClip = seq;
            Class taskClass = objc_getClass("FFXMLTranslationTask");
            if (!taskClass) { result = @{@"error": @"FFXMLTranslationTask class not found."}; return; }
            SEL taskFor = NSSelectorFromString(@"translationTaskForClips:");
            if (![(id)taskClass respondsToSelector:taskFor]) { result = @{@"error": @"translationTaskForClips: not available."}; return; }
            id task = ((id (*)(id, SEL, id))objc_msgSend)((id)taskClass, taskFor, @[eventClip]);
            if (!task) { result = @{@"error": @"Failed to create FCPXML export task."}; return; }
            Class optClass = objc_getClass("FFXMLExportOptions");
            id options = nil;
            if (optClass) {
                id optObj = [[optClass alloc] init];
                SEL initDef = NSSelectorFromString(@"initWithUserDefaults");
                options = [optObj respondsToSelector:initDef] ? ((id (*)(id, SEL))objc_msgSend)(optObj, initDef) : optObj;
            }
            SEL exportSel = NSSelectorFromString(@"exportToFile:withOptions:");
            if (![task respondsToSelector:exportSel]) { result = @{@"error": @"exportToFile:withOptions: not available."}; return; }
            BOOL ok = ((BOOL (*)(id, SEL, id, id))objc_msgSend)(task, exportSel, [NSURL fileURLWithPath:outPath], options);
            NSError *taskError = nil;
            SEL errSel = NSSelectorFromString(@"error");
            if ([task respondsToSelector:errSel]) taskError = ((id (*)(id, SEL))objc_msgSend)(task, errSel);
            if (!ok || taskError) {
                result = @{@"error": [NSString stringWithFormat:@"FCPXML export failed: %@", taskError.localizedDescription ?: @"unknown"]};
                return;
            }
            // FCP may unhide an empty PEWindow during export; close it (same fix as SpliceKit fcpxml.export).
            for (NSWindow *w in [[NSApp windows] copy]) {
                if (![NSStringFromClass([w class]) containsString:@"PEWindow"]) continue;
                if (!w.isVisible) continue;
                NSView *content = w.contentView;
                if (!content || content.subviews.count > 0) continue;
                [w close];
            }
            result = @{@"status": @"ok", @"path": outPath};
        } @catch (NSException *e) {
            result = @{@"error": [NSString stringWithFormat:@"FCPXML export exception: %@", e.reason ?: @"exception"]};
        }
    };
    if ([NSThread isMainThread]) work(); else dispatch_sync(dispatch_get_main_queue(), work);
    return result ?: @{@"error": @"FCPXML export failed."};
}

#pragma mark - Helper runner

static NSDictionary *ACRunArchiveBlocking(NSString *fcpxmlPath, NSString *outputDir, NSInteger handles,
                                          NSString *videoCodec, NSString *audioCodec) {
    NSString *helper = ACHelperPath();
    NSString *python = ACPythonPath();
    if (!helper.length) return @{@"error": @"archive_consolidate.py not found next to ArchiveConsolidate plugin."};
    if (!python.length) return @{@"error": @"python3 not found (Homebrew or system)."};
    NSError *dirErr = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
        return @{@"error": [NSString stringWithFormat:@"Cannot create output folder: %@", dirErr.localizedDescription ?: @""]};
    }
    NSString *uid = NSUUID.UUID.UUIDString;
    NSString *resultPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"archive_%@_result.json", uid]];
    NSString *outPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"archive_%@_out.txt", uid]];
    NSString *errPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"archive_%@_err.txt", uid]];
    @try {
        NSTask *task = [[NSTask alloc] init];
        task.launchPath = python;
        task.arguments = @[ helper, @"--input", fcpxmlPath, @"--outdir", outputDir,
                            @"--handles", [NSString stringWithFormat:@"%ld", (long)handles],
                            @"--video", videoCodec ?: @"prores422",
                            @"--audio", audioCodec ?: @"aac",
                            @"--result", resultPath ];
        NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
        if (!env[@"PATH"]) env[@"PATH"] = @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        env[@"PYTHONUNBUFFERED"] = @"1";
        task.environment = env;
        [[NSFileManager defaultManager] createFileAtPath:outPath contents:nil attributes:nil];
        [[NSFileManager defaultManager] createFileAtPath:errPath contents:nil attributes:nil];
        NSFileHandle *fhOut = [NSFileHandle fileHandleForWritingAtPath:outPath];
        NSFileHandle *fhErr = [NSFileHandle fileHandleForWritingAtPath:errPath];
        task.standardOutput = fhOut;
        task.standardError = fhErr;
        [task launch];
        [task waitUntilExit];
        int status = task.terminationStatus;
        @try { [fhOut closeFile]; [fhErr closeFile]; } @catch (id e) {}
        NSData *rd = [NSData dataWithContentsOfFile:resultPath];
        NSDictionary *res = nil;
        if (rd.length) {
            id obj = [NSJSONSerialization JSONObjectWithData:rd options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) res = obj;
        }
        NSString *errText = [NSString stringWithContentsOfFile:errPath encoding:NSUTF8StringEncoding error:nil] ?: @"";
        NSString *outText = [NSString stringWithContentsOfFile:outPath encoding:NSUTF8StringEncoding error:nil] ?: @"";
        if (outText.length) ACLog(@"helper stdout:\n%@", outText.length > 6000 ? [outText substringFromIndex:outText.length - 6000] : outText);
        if (errText.length) ACLog(@"helper stderr:\n%@", errText.length > 6000 ? [errText substringFromIndex:errText.length - 6000] : errText);
        [[NSFileManager defaultManager] removeItemAtPath:resultPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:errPath error:nil];
        if (status != 0 || !res) {
            NSString *detail = errText.length ? [errText substringFromIndex:(errText.length > 1200 ? errText.length - 1200 : 0)] : @"";
            return @{@"error": [NSString stringWithFormat:@"Archive helper failed (exit %d). %@", status, detail]};
        }
        return res;
    } @catch (NSException *e) {
        return @{@"error": [NSString stringWithFormat:@"Archive helper exception: %@", e.reason ?: @"exception"]};
    }
}

// Full pipeline (may be called from background; FCPXML export hops to main).
static NSDictionary *ACArchiveBlocking(NSString *parentDir, NSInteger handles, NSString *videoCodec, NSString *audioCodec) {
    __block id seq = nil;
    __block NSString *seqName = nil;
    void (^getSeq)(void) = ^{
        seq = ACSequence(NULL);
        seqName = ACStr(ACMsg(seq, "displayName"), 200);
    };
    if ([NSThread isMainThread]) getSeq(); else dispatch_sync(dispatch_get_main_queue(), getSeq);
    if (!seq) return @{@"error": @"No active timeline in Final Cut Pro."};
    NSString *base = ACSanitize(seqName);
    NSString *outDir = [parentDir stringByAppendingPathComponent:base];
    NSString *tmpXML = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"archive_%@.fcpxml", NSUUID.UUID.UUIDString]];
    NSDictionary *exp = ACExportActiveFCPXML(tmpXML);
    if (exp[@"error"]) return exp;
    NSDictionary *res = ACRunArchiveBlocking(tmpXML, outDir, handles, videoCodec, audioCodec);
    [[NSFileManager defaultManager] removeItemAtPath:tmpXML error:nil];
    if ([res isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *m = [res mutableCopy];
        if (m[@"fcpxml"]) {
            NSString *p = m[@"fcpxml"];
            if (![p isAbsolutePath]) m[@"fcpxml"] = [outDir stringByAppendingPathComponent:p];
        }
        return m;
    }
    return @{@"error": @"Archive helper returned no result."};
}

#pragma mark - RPC

typedef NSDictionary *(^ACHandler)(NSDictionary *);
static void ACRegisterRPC(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            void (*reg)(NSString *, ACHandler, NSDictionary *) =
                (void (*)(NSString *, ACHandler, NSDictionary *))dlsym(RTLD_DEFAULT, "SpliceKit_registerPluginMethod");
            if (!reg) return;
            reg(@"archive.run", ^NSDictionary *(NSDictionary *p) {
                @try {
                    if ([NSThread isMainThread]) return @{@"error": @"archive.run must not be called on the main thread"};
                    NSString *parent = p[@"output_dir"];
                    if (![parent isKindOfClass:[NSString class]] || !parent.length) return @{@"error": @"output_dir required"};
                    NSInteger handles = [p[@"handles_frames"] respondsToSelector:@selector(integerValue)] ? [p[@"handles_frames"] integerValue] : 25;
                    if (handles < 0) handles = 0; if (handles > 500) handles = 500;
                    NSString *vc = [p[@"video_codec"] isKindOfClass:[NSString class]] ? p[@"video_codec"] : @"prores422";
                    NSString *ac = [p[@"audio_codec"] isKindOfClass:[NSString class]] ? p[@"audio_codec"] : @"aac";
                    NSDictionary *r = ACArchiveBlocking(parent, handles, vc, ac);
                    return r ?: @{@"error": @"no result"};
                } @catch (id e) { return @{@"error": ACStr(e, 200)}; }
            }, @{ @"description": @"Archive/consolidate active timeline (params: output_dir, handles_frames, video_codec, audio_codec)" });
            reg(@"archive.activeInfo", ^NSDictionary *(NSDictionary *p) {
                __block NSDictionary *out = nil;
                void (^b)(void) = ^{
                    id seq = ACSequence(NULL);
                    out = @{@"sequence": ACStr(ACMsg(seq, "displayName"), 200) ?: @"",
                            @"hasTimeline": @(seq != nil)};
                };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return out ?: @{@"error": @"no result"};
            }, @{ @"description": @"Debug: active timeline info for archive" });
        });
    });
}

#pragma mark - UI

@interface ACController : NSObject
+ (instancetype)shared;
- (void)menuAction:(id)sender;
- (void)runInteractive;
- (void)startArchiveToParent:(NSString *)parent handles:(NSInteger)handles video:(NSString *)video audio:(NSString *)audio;
@end

static NSPanel *gProgressPanel = nil;
static NSTextField *gProgressLabel = nil;
static void ACShowProgress(NSString *text) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACShowProgress(text); }); return; }
    if (!gProgressPanel) {
        gProgressPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 100)
                                                     styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow)
                                                       backing:NSBackingStoreBuffered defer:NO];
        gProgressPanel.title = @"Archive / Consolidate";
        gProgressPanel.level = NSFloatingWindowLevel;
        gProgressPanel.hidesOnDeactivate = NO;
        gProgressPanel.releasedWhenClosed = NO;
        NSProgressIndicator *sp = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 58, 24, 24)];
        sp.style = NSProgressIndicatorStyleSpinning;
        sp.usesThreadedAnimation = YES;
        [sp startAnimation:nil];
        [gProgressPanel.contentView addSubview:sp];
        gProgressLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(54, 18, 346, 60)];
        gProgressLabel.bezeled = NO; gProgressLabel.drawsBackground = NO; gProgressLabel.editable = NO; gProgressLabel.selectable = NO;
        gProgressLabel.usesSingleLineMode = NO;
        gProgressLabel.lineBreakMode = NSLineBreakByWordWrapping;
        gProgressLabel.font = [NSFont systemFontOfSize:12];
        gProgressLabel.stringValue = text ?: @"Archiving...";
        [gProgressPanel.contentView addSubview:gProgressLabel];
        [gProgressPanel center];
    } else {
        gProgressLabel.stringValue = text ?: @"Archiving...";
    }
    [gProgressPanel orderFrontRegardless];
}
static void ACHideProgress(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACHideProgress(); }); return; }
    if (gProgressPanel) [gProgressPanel orderOut:nil];
}

static void ACShowResultAlert(NSDictionary *res) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACShowResultAlert(res); }); return; }
    NSAlert *alert = [[NSAlert alloc] init];
    if (![res isKindOfClass:[NSDictionary class]] || res[@"error"]) {
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"Archive / Consolidate failed";
        alert.informativeText = [NSString stringWithFormat:@"%@", ([res isKindOfClass:[NSDictionary class]] ? res[@"error"] : nil) ?: @"unknown error"];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    BOOL partial = ![res[@"status"] isEqual:@"ok"];
    alert.messageText = partial ? @"Archive finished with errors" : @"Archive ready";
    NSMutableString *info = [NSMutableString string];
    if (res[@"fcpxml"]) [info appendFormat:@"FCPXML: %@\n", res[@"fcpxml"]];
    if (res[@"output_dir"]) [info appendFormat:@"Folder: %@\n", res[@"output_dir"]];
    NSArray *copied = [res[@"copied"] isKindOfClass:[NSArray class]] ? res[@"copied"] : @[];
    NSArray *trans = [res[@"transcoded"] isKindOfClass:[NSArray class]] ? res[@"transcoded"] : @[];
    NSArray *warn = [res[@"warnings"] isKindOfClass:[NSArray class]] ? res[@"warnings"] : @[];
    NSArray *errs = [res[@"errors"] isKindOfClass:[NSArray class]] ? res[@"errors"] : @[];
    [info appendFormat:@"\nCopied whole: %lu\nTranscoded: %lu\n", (unsigned long)copied.count, (unsigned long)trans.count];
    if (warn.count) [info appendFormat:@"Warnings: %lu\n", (unsigned long)warn.count];
    if (errs.count) {
        [info appendFormat:@"\nErrors (%lu):\n", (unsigned long)errs.count];
        for (NSUInteger i = 0; i < MIN(errs.count, 6); i++) [info appendFormat:@"• %@\n", errs[i]];
    }
    alert.informativeText = info;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

@implementation ACController
+ (instancetype)shared {
    static ACController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[ACController alloc] init]; });
    return c;
}
- (void)menuAction:(id)sender {
    @try { [self runInteractive]; } @catch (NSException *e) {
        ACLog(@"menuAction exception: %@", e);
        ACShowResultAlert(@{@"error": [NSString stringWithFormat:@"Error: %@", e.reason ?: @"exception"]});
    }
}
- (void)runInteractive {
    @try {
        id seq = ACSequence(NULL);
        if (!seq) { ACShowResultAlert(@{@"error": @"No open timeline in Final Cut Pro."}); return; }
        NSString *seqName = ACStr(ACMsg(seq, "displayName"), 200) ?: @"Timeline";
        NSOpenPanel *op = [NSOpenPanel openPanel];
        op.title = @"Archive / Consolidate - Choose Parent Folder";
        op.prompt = @"Choose Folder";
        op.message = [NSString stringWithFormat:@"A folder \"%@\" with FCPXML + Media will be created here.", ACSanitize(seqName)];
        op.canChooseDirectories = YES;
        op.canChooseFiles = NO;
        op.canCreateDirectories = YES;
        op.allowsMultipleSelection = NO;
        if ([op runModal] != NSModalResponseOK || !op.URL) return;
        NSString *parent = op.URL.path;

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Archive / Consolidate";
        alert.informativeText = [NSString stringWithFormat:@"Timeline: %@\nFCPXML + Media folder will be created.\n\nNormal clips are transcoded with handles; alpha sources, stills, Titles and GFX are copied whole. Transition handles get the configured handles added on top.", seqName];
        NSView *acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 460, 116)];
        NSTextField *lblH = [NSTextField labelWithString:@"Handles, frames:"];
        lblH.frame = NSMakeRect(0, 90, 140, 20);
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(146, 87, 80, 24)];
        field.stringValue = @"25";
        NSTextField *lblV = [NSTextField labelWithString:@"Video codec:"];
        lblV.frame = NSMakeRect(0, 58, 140, 20);
        NSPopUpButton *popV = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(146, 53, 300, 26) pullsDown:NO];
        [popV addItemsWithTitles:@[ @"ProRes 422 Proxy", @"ProRes 422", @"ProRes 422 HQ", @"H.264 (CRF 18)" ]];
        NSTextField *lblA = [NSTextField labelWithString:@"Audio codec:"];
        lblA.frame = NSMakeRect(0, 26, 140, 20);
        NSPopUpButton *popA = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(146, 21, 300, 26) pullsDown:NO];
        [popA addItemsWithTitles:@[ @"AAC 320 kbps", @"PCM 24-bit" ]];
        NSTextField *lbl2 = [NSTextField labelWithString:@"0-500; handles are clamped to source file edges. Transition handle = transition duration / 2."];
        lbl2.frame = NSMakeRect(0, 0, 460, 18);
        lbl2.font = [NSFont systemFontOfSize:11];
        lbl2.textColor = [NSColor secondaryLabelColor];
        [acc addSubview:lblH]; [acc addSubview:field]; [acc addSubview:lblV]; [acc addSubview:popV]; [acc addSubview:lblA]; [acc addSubview:popA]; [acc addSubview:lbl2];
        alert.accessoryView = acc;
        [alert addButtonWithTitle:@"Archive"];
        [alert addButtonWithTitle:@"Cancel"];
        [alert layout];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
        NSInteger frames = field.stringValue.integerValue;
        if (frames < 0) frames = 0; if (frames > 500) frames = 500;
        NSArray *vcodes = @[ @"prores422proxy", @"prores422", @"prores422hq", @"h264" ];
        NSArray *acodes = @[ @"aac", @"pcm" ];
        NSInteger vi = popV.indexOfSelectedItem; if (vi < 0 || vi >= (NSInteger)vcodes.count) vi = 1;
        NSInteger ai = popA.indexOfSelectedItem; if (ai < 0 || ai >= (NSInteger)acodes.count) ai = 0;
        [self startArchiveToParent:parent handles:frames video:vcodes[vi] audio:acodes[ai]];
    } @catch (NSException *e) {
        ACLog(@"runInteractive exception: %@", e);
        ACShowResultAlert(@{@"error": [NSString stringWithFormat:@"Dialog error: %@", e.reason ?: @"exception"]});
    }
}
- (void)startArchiveToParent:(NSString *)parent handles:(NSInteger)handles video:(NSString *)video audio:(NSString *)audio {
    ACShowProgress(@"Copying source media represented by local paths and transcoding...");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = ACArchiveBlocking(parent, handles, video, audio);
        ACHideProgress();
        ACShowResultAlert(res);
    });
}
@end

#pragma mark - Menu / bootstrap

static BOOL gMenuInstalled = NO;
static void ACInstallMenu(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ ACInstallMenu(); }); return; }
    if (gMenuInstalled) return;
    @try {
        NSMenu *mainMenu = [NSApp mainMenu];
        NSMenuItem *splicesItem = nil;
        if (mainMenu) for (NSMenuItem *it in mainMenu.itemArray) {
            if ([it.title isEqualToString:@"Splices"]) { splicesItem = it; break; }
        }
        if (!splicesItem || !splicesItem.submenu) {
            static int retries = 0;
            if (++retries <= 240) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ACInstallMenu(); });
            } else ACLog(@"menu install gave up: Splices menu not found");
            return;
        }
        NSMenu *menu = splicesItem.submenu;
        for (NSMenuItem *it in menu.itemArray) if ([it.title isEqualToString:@"Archive / Consolidate…"]) { gMenuInstalled = YES; return; }
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Archive / Consolidate…" action:@selector(menuAction:) keyEquivalent:@""];
        item.target = [ACController shared];
        [menu addItem:item];
        gMenuInstalled = YES;
        ACLog(@"menu item installed in Splices");
    } @catch (id e) { ACLog(@"menu install exception: %@", ACStr(e, 200)); }
}

static void ACBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ACRegisterRPC();
        dispatch_async(dispatch_get_main_queue(), ^{ ACInstallMenu(); });
    });
}
__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) { (void)api; ACBootstrap(); }
__attribute__((constructor)) static void ac_ctor(void) { ACBootstrap(); }
