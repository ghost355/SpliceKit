//
//  SectionsSetDuration.m — SpliceKit native plugin
//
//  Adds "Set Duration…" to the right-click menu of SpliceKit's Sections bar.
//  Lets you type an exact duration (seconds) for a section instead of dragging
//  its edge. Following sections are shifted to stay contiguous.
//

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreMedia/CoreMedia.h>
#import <stdio.h>
#import <time.h>

static NSString *g_logPath = nil;

static void SKLog(NSString *fmt, ...) {
    if (!g_logPath) return;
    @try {
        char ts[32] = {0};
        time_t t = time(NULL);
        struct tm tmv;
        localtime_r(&t, &tmv);
        strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);
        va_list args;
        va_start(args, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
        va_end(args);
        FILE *f = fopen(g_logPath.fileSystemRepresentation, "a");
        if (!f) return;
        fprintf(f, "[%s] %s\n", ts, msg.UTF8String ?: "");
        fclose(f);
    } @catch (NSException *e) { }
}

static NSString *SKPluginDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/SpliceKit/plugins/com.pavel.sections-set-duration"];
}


// ---------------------------------------------------------------------------
#pragma mark - Timecode helpers

static double SKCurrentFPS(void) {
    @try {
        Class appCls = NSClassFromString(@"PEAppController");
        if (!appCls) return 25.0;
        id app = ((id (*)(id, SEL))objc_msgSend)(appCls, NSSelectorFromString(@"appController"));
        if (!app) return 25.0;
        id mod = [app valueForKey:@"activeEditorModule"];
        if (!mod) return 25.0;
        id seq = [mod valueForKey:@"sequence"];
        if (!seq) return 25.0;
        SEL sel = NSSelectorFromString(@"frameDuration");
        if (![seq respondsToSelector:sel]) return 25.0;
        CMTime fd = ((CMTime (*)(id, SEL))objc_msgSend)(seq, sel);
        if (fd.value > 0 && fd.timescale > 0) {
            double fps = (double)fd.timescale / (double)fd.value;
            if (fps > 1.0 && fps < 1000.0) return fps;
        }
    } @catch (NSException *e) { }
    return 25.0;
}

static NSString *SKFormatTimecode(double seconds, double fps) {
    if (!(fps > 1.0)) fps = 25.0;
    if (seconds < 0) seconds = 0;
    long long totalFrames = llround(seconds * fps);
    long long f = totalFrames % (long long)llround(fps);
    long long totalSeconds = totalFrames / (long long)llround(fps);
    long long s = totalSeconds % 60;
    long long m = (totalSeconds / 60) % 60;
    long long h = totalSeconds / 3600;
    return [NSString stringWithFormat:@"%02lld:%02lld:%02lld:%02lld", h, m, s, f];
}

// Accepts "HH:MM:SS:FF", "MM:SS:FF", "SS:FF", "HH:MM:SS" and plain seconds.
static BOOL SKParseTimecode(NSString *input, double fps, double *outSeconds) {
    if (!input) return NO;
    NSString *trimmed = [input stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return NO;
    if (!(fps > 1.0)) fps = 25.0;

    NSArray *parts = [trimmed componentsSeparatedByString:@":"];
    if (parts.count == 1) {
        NSScanner *sc = [NSScanner scannerWithString:trimmed];
        double v = 0;
        if (![sc scanDouble:&v] || !sc.isAtEnd) return NO;
        if (v < 0) return NO;
        *outSeconds = v;
        return YES;
    }
    if (parts.count > 4) return NO;

    double values[4] = {0, 0, 0, 0};
    for (NSUInteger i = 0; i < parts.count; i++) {
        NSString *p = parts[i];
        if (p.length == 0) return NO;
        NSScanner *sc = [NSScanner scannerWithString:p];
        double v = 0;
        if (![sc scanDouble:&v] || !sc.isAtEnd || v < 0) return NO;
        values[i] = v;
    }
    double h = 0, m = 0, s = 0, f = 0;
    switch (parts.count) {
        case 2: s = values[0]; f = values[1]; break;
        case 3: m = values[0]; s = values[1]; f = values[2]; break;
        case 4: h = values[0]; m = values[1]; s = values[2]; f = values[3]; break;
    }
    if (f >= fps) return NO;
    *outSeconds = h * 3600.0 + m * 60.0 + s + f / fps;
    return YES;
}

static void SKSetDurationAction(id self, SEL _cmd, NSMenuItem *sender) {
    @try {
        id sec = [self valueForKey:@"clickedSection"];
        if (!sec) return;
        double fps = SKCurrentFPS();
        double start = [[sec valueForKey:@"startTime"] doubleValue];
        double end = [[sec valueForKey:@"endTime"] doubleValue];
        double current = end - start;
        if (current < 0) current = 0;

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Set Section Duration";
        alert.informativeText = [NSString stringWithFormat:
            @"Section “%@” starts at %@ (%.2f s).\nEnter duration as timecode HH:MM:SS:FF (or seconds):",
            [sec valueForKey:@"label"] ?: @"Section", SKFormatTimecode(start, fps), start];
        [alert addButtonWithTitle:@"OK"];
        [alert addButtonWithTitle:@"Cancel"];

        NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 180, 24)];
        input.stringValue = SKFormatTimecode(current, fps);
        alert.accessoryView = input;
        [alert layout];
        [alert.window makeFirstResponder:input];
        [input selectText:nil];

        if ([alert runModal] != NSAlertFirstButtonReturn) return;

        double duration = 0;
        if (!SKParseTimecode(input.stringValue, fps, &duration)) {
            NSBeep();
            return;
        }
        if (!(duration > 0.01 && duration < 100000.0)) {
            NSBeep();
            return;
        }

        [sec setValue:@(start + duration) forKey:@"endTime"];

        // Re-tile the sections that follow so the bar stays contiguous.
        NSArray *all = [self valueForKey:@"sections"];
        if ([all isKindOfClass:[NSArray class]]) {
            NSArray *sorted = [all sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
                double sa = [[a valueForKey:@"startTime"] doubleValue];
                double sb = [[b valueForKey:@"startTime"] doubleValue];
                if (sa < sb) return NSOrderedAscending;
                if (sa > sb) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            BOOL after = NO;
            double prevEnd = start + duration;
            for (id s in sorted) {
                if (s == sec) { after = YES; continue; }
                if (!after) continue;
                double sStart = [[s valueForKey:@"startTime"] doubleValue];
                double sEnd = [[s valueForKey:@"endTime"] doubleValue];
                double dur = sEnd - sStart;
                if (dur < 0) dur = 0;
                [s setValue:@(prevEnd) forKey:@"startTime"];
                [s setValue:@(prevEnd + dur) forKey:@"endTime"];
                prevEnd += dur;
            }
        }

        if ([self respondsToSelector:NSSelectorFromString(@"rebuildLayers")]) {
            ((void (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"rebuildLayers"));
        }
        if ([self respondsToSelector:NSSelectorFromString(@"saveSections")]) {
            ((void (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"saveSections"));
        }
        SKLog(@"set duration %.2fs for section starting %.2fs", duration, start);
    } @catch (NSException *e) {
        SKLog(@"setDuration failed: %@ — %@", e.name, e.reason);
        NSBeep();
    }
}

static NSMenu *(*g_origMenuForEvent)(id, SEL, NSEvent *) = NULL;

static NSMenu *SKMenuForEvent(id self, SEL _cmd, NSEvent *event) {
    NSMenu *menu = g_origMenuForEvent ? g_origMenuForEvent(self, _cmd, event) : nil;
    @try {
        id sec = [self valueForKey:@"clickedSection"];
        if (menu && sec) {
            NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Set Duration…"
                                                          action:@selector(sk_setDuration:)
                                                   keyEquivalent:@""];
            item.target = self;
            NSInteger insertAt = -1;
            for (NSInteger i = 0; i < menu.numberOfItems; i++) {
                NSString *title = [menu itemAtIndex:i].title;
                if ([title isEqualToString:@"Rename Section…"]) { insertAt = i + 1; break; }
            }
            if (insertAt >= 0) [menu insertItem:item atIndex:insertAt];
            else [menu addItem:item];
        }
    } @catch (NSException *e) { }
    return menu;
}

static BOOL SKInstall(void) {
    Class cls = NSClassFromString(@"SpliceKitSectionsBarView");
    if (!cls) return NO;
    @try {
        if (!class_getInstanceMethod(cls, @selector(sk_setDuration:))) {
            class_addMethod(cls, @selector(sk_setDuration:), (IMP)SKSetDurationAction, "v@:@");
        }
        Method m = class_getInstanceMethod(cls, @selector(menuForEvent:));
        if (!m) return NO;
        IMP cur = method_getImplementation(m);
        if (cur != (IMP)SKMenuForEvent) {
            g_origMenuForEvent = (NSMenu *(*)(id, SEL, NSEvent *))cur;
            method_setImplementation(m, (IMP)SKMenuForEvent);
        }
        return YES;
    } @catch (NSException *e) {
        SKLog(@"install failed: %@", e.reason);
        return NO;
    }
}

static void SKBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            [[NSFileManager defaultManager] createDirectoryAtPath:SKPluginDir()
                                      withIntermediateDirectories:YES attributes:nil error:NULL];
            g_logPath = [[SKPluginDir() stringByAppendingPathComponent:@"plugin.log"] retain];
            if (SKInstall()) {
                SKLog(@"installed");
            } else {
                // SpliceKit may still be loading its UI classes — retry briefly.
                for (int i = 0; i < 40; i++) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        @try { if (SKInstall()) SKLog(@"installed late"); } @catch (NSException *e) { }
                    });
                }
            }
        } @catch (NSException *e) { }
    });
}

__attribute__((constructor))
static void SKCtor(void) { @try { SKBootstrap(); } @catch (NSException *e) { } }

void SpliceKitPlugin_init(void *api) { @try { SKBootstrap(); } @catch (NSException *e) { } }
