//
//  SpliceKitExportWindowCleanup.m
//  SpliceKit
//
//  FCP 13 un-hides a dormant empty PEWindow (a blank "Final Cut Pro" window
//  whose contentView has no subviews) as a side effect of XML export. For
//  programmatic exports (`fcpxml.export`, ArchiveConsolidate) the callers clean
//  it up after exportToFile:withOptions:. Native File > Export XML… goes
//  through FCP's own FFAnchoredTimelineModule / FFXMLTranslationTask methods,
//  so we wrap those entry points and watch for the stray window until the
//  export finishes (it can be asynchronous).
//

#import "SpliceKit.h"
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

static BOOL sExportWindowCleanupInstalled = NO;
static NSTimer *sEmptyPEWindowWatchTimer = nil;
static NSTimeInterval sEmptyPEWindowWatchUntil = 0;

static BOOL SpliceKit_isEmptyPEWindow(NSWindow *w) {
    if (![w isKindOfClass:[NSWindow class]]) return NO;
    if (!w.isVisible) return NO;
    NSString *cls = NSStringFromClass([w class]);
    if (![cls containsString:@"PEWindow"]) return NO;
    NSView *content = w.contentView;
    if (!content) return NO;
    return content.subviews.count == 0;
}

static NSInteger SpliceKit_closeEmptyPEWindowsOnMain(NSString *reason, BOOL verbose) {
    NSInteger closed = 0;
    for (NSWindow *w in [[NSApp windows] copy]) {
        if (!SpliceKit_isEmptyPEWindow(w)) continue;
        if (verbose) {
            SpliceKit_log(@"[Export] Closing empty PEWindow %@ (%@, frame %@) via %@",
                          w, NSStringFromClass([w class]), NSStringFromRect(w.frame), reason ?: @"?");
        }
        [w close];
        closed++;
    }
    return closed;
}

static void SpliceKit_sweepEmptyPEWindows(NSString *reason, BOOL verbose) {
    if ([NSThread isMainThread]) {
        SpliceKit_closeEmptyPEWindowsOnMain(reason, verbose);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            SpliceKit_closeEmptyPEWindowsOnMain(reason, verbose);
        });
    }
}

// Native XML export may hand off to a background task; keep polling for a few
// minutes so a window that appears after the export call returns is caught too.
static void SpliceKit_armEmptyPEWindowWatch(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        sEmptyPEWindowWatchUntil = CACurrentMediaTime() + 300.0;
        SpliceKit_closeEmptyPEWindowsOnMain(reason, YES);
        if (sEmptyPEWindowWatchTimer) return;

        NSTimer *timer = [NSTimer timerWithTimeInterval:0.5
                                                repeats:YES
                                                  block:^(NSTimer *t) {
            SpliceKit_closeEmptyPEWindowsOnMain(@"export-watch", YES);
            if (CACurrentMediaTime() >= sEmptyPEWindowWatchUntil) {
                [t invalidate];
                if (sEmptyPEWindowWatchTimer == t) sEmptyPEWindowWatchTimer = nil;
            }
        }];
        sEmptyPEWindowWatchTimer = timer;
        SpliceKit_log(@"[Export] Watching for empty PEWindow (%@)", reason ?: @"?");
        NSRunLoop *rl = [NSRunLoop mainRunLoop];
        [rl addTimer:timer forMode:NSRunLoopCommonModes];
        [rl addTimer:timer forMode:NSModalPanelRunLoopMode];
    });
}

#pragma mark - FFXMLTranslationTask / FFAnchoredTimelineModule wrappers

static IMP sOrigExportToFileWithOptions = NULL;
static IMP sOrigExportToFileWithOptionsDelegate = NULL;
static IMP sOrigExportToUserSelectedFile = NULL;
static IMP sOrigExportXMLAction = NULL;

static BOOL SpliceKit_swizzled_exportToFileWithOptions(id self, SEL _cmd, id file, id options) {
    BOOL ok = NO;
    @try {
        ok = sOrigExportToFileWithOptions
            ? ((BOOL (*)(id, SEL, id, id))sOrigExportToFileWithOptions)(self, _cmd, file, options)
            : NO;
    } @finally {
        SpliceKit_armEmptyPEWindowWatch(@"FFXMLTranslationTask.exportToFile:withOptions:");
    }
    return ok;
}

static BOOL SpliceKit_swizzled_exportToFileWithOptionsDelegate(id self, SEL _cmd, id file, id options, id delegate) {
    BOOL ok = NO;
    @try {
        ok = sOrigExportToFileWithOptionsDelegate
            ? ((BOOL (*)(id, SEL, id, id, id))sOrigExportToFileWithOptionsDelegate)(self, _cmd, file, options, delegate)
            : NO;
    } @finally {
        SpliceKit_armEmptyPEWindowWatch(@"FFXMLTranslationTask.exportToFile:withOptions:taskDelegate:");
    }
    return ok;
}

static BOOL SpliceKit_swizzled_exportToUserSelectedFile(id self, SEL _cmd) {
    BOOL ok = NO;
    @try {
        ok = sOrigExportToUserSelectedFile
            ? ((BOOL (*)(id, SEL))sOrigExportToUserSelectedFile)(self, _cmd)
            : NO;
    } @finally {
        SpliceKit_armEmptyPEWindowWatch(@"FFXMLTranslationTask.exportToUserSelectedFile");
    }
    return ok;
}

static void SpliceKit_swizzled_exportXMLAction(id self, SEL _cmd, id sender) {
    @try {
        if (sOrigExportXMLAction) {
            ((void (*)(id, SEL, id))sOrigExportXMLAction)(self, _cmd, sender);
        }
    } @finally {
        SpliceKit_armEmptyPEWindowWatch(@"FFAnchoredTimelineModule.exportXML:");
    }
}

static void SpliceKit_logPEWindowSnapshot(NSString *tag) {
    NSInteger total = 0, visible = 0, empty = 0;
    NSMutableArray<NSString *> *windows = [NSMutableArray array];
    for (NSWindow *w in [[NSApp windows] copy]) {
        NSString *cls = NSStringFromClass([w class]);
        if (![cls containsString:@"PEWindow"]) continue;
        total++;
        NSView *content = w.contentView;
        NSUInteger subs = content ? content.subviews.count : 0;
        if (w.isVisible) visible++;
        if (SpliceKit_isEmptyPEWindow(w)) empty++;
        [windows addObject:[NSString stringWithFormat:@"%@ visible=%d key=%d main=%d frame=%@ subs=%lu",
                            w, w.isVisible, w.isKeyWindow, w.isMainWindow,
                            NSStringFromRect(w.frame), (unsigned long)subs]];
    }
    SpliceKit_log(@"[Export] PEWindow snapshot (%@): total=%ld visible=%ld emptyVisible=%ld",
                  tag, (long)total, (long)visible, (long)empty);
    for (NSString *line in windows) SpliceKit_log(@"[Export]   %@", line);
}

void SpliceKit_installExportWindowCleanup(void) {
    if (sExportWindowCleanupInstalled) return;
    sExportWindowCleanupInstalled = YES;

    Class taskClass = objc_getClass("FFXMLTranslationTask");
    if (taskClass) {
        SEL sel = NSSelectorFromString(@"exportToFile:withOptions:");
        if ([taskClass instancesRespondToSelector:sel]) {
            sOrigExportToFileWithOptions = SpliceKit_swizzleMethod(taskClass, sel,
                (IMP)SpliceKit_swizzled_exportToFileWithOptions);
        }
        sel = NSSelectorFromString(@"exportToFile:withOptions:taskDelegate:");
        if ([taskClass instancesRespondToSelector:sel]) {
            sOrigExportToFileWithOptionsDelegate = SpliceKit_swizzleMethod(taskClass, sel,
                (IMP)SpliceKit_swizzled_exportToFileWithOptionsDelegate);
        }
        sel = NSSelectorFromString(@"exportToUserSelectedFile");
        if ([taskClass instancesRespondToSelector:sel]) {
            sOrigExportToUserSelectedFile = SpliceKit_swizzleMethod(taskClass, sel,
                (IMP)SpliceKit_swizzled_exportToUserSelectedFile);
        }
    } else {
        SpliceKit_log(@"[Export] WARNING: FFXMLTranslationTask class not found");
    }

    Class timelineClass = objc_getClass("FFAnchoredTimelineModule");
    if (timelineClass) {
        SEL sel = NSSelectorFromString(@"exportXML:");
        if ([timelineClass instancesRespondToSelector:sel]) {
            sOrigExportXMLAction = SpliceKit_swizzleMethod(timelineClass, sel,
                (IMP)SpliceKit_swizzled_exportXMLAction);
        }
    } else {
        SpliceKit_log(@"[Export] WARNING: FFAnchoredTimelineModule class not found");
    }

    SpliceKit_log(@"[Export] Window cleanup installed (task=%@, timeline=%@)",
                  taskClass ? @"yes" : @"no", timelineClass ? @"yes" : @"no");
    dispatch_async(dispatch_get_main_queue(), ^{
        SpliceKit_logPEWindowSnapshot(@"install");
        // If an export already left a blank window behind, clean it up now.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SpliceKit_closeEmptyPEWindowsOnMain(@"install-sweep", YES);
        });
    });
}
