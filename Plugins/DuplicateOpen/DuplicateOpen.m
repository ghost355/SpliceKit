//
//  DuplicateOpen.m — SpliceKit native plugin
//
//  Splices ▸ Open Duplicate Project on Cmd-D (toggle, default ON)
//  When Cmd-D (Edit > Duplicate) duplicates a project from the browser, open the
//  new duplicate project in the timeline automatically.
//
//  Mechanism: FCP creates project duplicates through
//  +[FFLibraryTask prepareMove:to:options:copy:isSnapshot:moveLibrary:error:].
//  We capture the destination library's projects before, let the task finish,
//  identify the new project and call -[PEEditorContainerModule loadEditorForSequence:].
//  Clip/title duplicates do not create a project via prepareMove and are untouched.
//

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>

#pragma mark - Helpers / log

static NSString *DODir(void) {
    Dl_info info;
    if (dladdr((void *)&DODir, &info) && info.dli_fname)
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.duplicate-open"];
}
static void DOLog(NSString *fmt, ...) {
    @autoreleasepool {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), msg ?: @""];
        FILE *f = fopen([[DODir() stringByAppendingPathComponent:@"duplicateopen.log"] fileSystemRepresentation], "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    }
}
static id DOMsg(id o, const char *sel) {
    if (!o) return nil;
    SEL s = sel_registerName(sel);
    if (![o respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, s);
}
static BOOL DOBool(id o, const char *sel) {
    if (!o) return NO;
    SEL s = sel_registerName(sel);
    if (![o respondsToSelector:s]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(o, s);
}
static NSString *DOStr(id o, NSUInteger max) {
    if (!o) return nil;
    NSString *s = [o isKindOfClass:[NSString class]] ? (NSString *)o : [o description];
    if (max && s.length > max) s = [s substringToIndex:max];
    return s ?: @"";
}

static BOOL gEnabled = YES;
static BOOL gLoaded = NO;
static void DOLoadConfig(void) {
    if (gLoaded) return;
    gLoaded = YES;
    @try {
        NSData *d = [NSData dataWithContentsOfFile:[DODir() stringByAppendingPathComponent:@"settings.json"]];
        if (!d) return;
        id o = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([o isKindOfClass:[NSDictionary class]] && ((NSDictionary *)o)[@"enabled"] != nil)
            gEnabled = [((NSDictionary *)o)[@"enabled"] boolValue];
    } @catch (id e) { DOLog(@"load config exception %@", e); }
}
static void DOSaveConfig(void) {
    @try {
        NSData *d = [NSJSONSerialization dataWithJSONObject:@{@"enabled": @(gEnabled)} options:NSJSONWritingPrettyPrinted error:nil];
        if (d) [d writeToFile:[DODir() stringByAppendingPathComponent:@"settings.json"] atomically:YES];
    } @catch (id e) { DOLog(@"save config exception %@", e); }
}

#pragma mark - Project/library inspection

static NSArray *DOProjects(id lib) {
    if (!lib) return nil;
    @try {
        id events = DOMsg(lib, "events");
        if (!events || ![events conformsToProtocol:@protocol(NSFastEnumeration)]) return nil;
        NSMutableArray *out = [NSMutableArray array];
        for (id ev in events) {
            id projects = DOMsg(ev, "projects");
            if (!projects || ![projects conformsToProtocol:@protocol(NSFastEnumeration)]) continue;
            for (id pr in projects) if (pr) [out addObject:pr];
        }
        return out;
    } @catch (id e) { DOLog(@"projects enumerate exception %@", e); return nil; }
}
static id DOLibraryFromObject(id dest) {
    @try {
        for (int i = 0; dest && i < 4; i++) {
            if ([dest respondsToSelector:sel_registerName("events")] && [dest respondsToSelector:sel_registerName("URL")]) return dest;
            SEL lsel = sel_registerName("library");
            if ([dest respondsToSelector:lsel]) dest = ((id (*)(id, SEL))objc_msgSend)(dest, lsel);
            else break;
        }
    } @catch (id e) { }
    return nil;
}
static id DOActiveLibrary(void) {
    @try {
        id (*getTL)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
        id tl = getTL ? getTL() : nil;
        id seq = DOMsg(tl, "sequence");
        id lib = DOMsg(seq, "library");
        if (lib) return lib;
    } @catch (id e) { }
    return nil;
}
static void DOCollectItems(id o, NSMutableArray *out, int depth) {
    if (!o || depth > 4) return;
    if ([o isKindOfClass:[NSArray class]] || [o isKindOfClass:[NSSet class]] || [o isKindOfClass:[NSOrderedSet class]]) {
        for (id x in o) DOCollectItems(x, out, depth + 1);
        return;
    }
    if ([o isKindOfClass:[NSDictionary class]]) {
        for (id x in [(NSDictionary *)o allValues]) DOCollectItems(x, out, depth + 1);
        return;
    }
    [out addObject:o];
}
static BOOL DOIsProjectSequence(id seq) {
    if (!seq) return NO;
    @try {
        if ([seq respondsToSelector:sel_registerName("isProject")] && DOBool(seq, "isProject")) return YES;
    } @catch (id e) { }
    return NO;
}
static id DOSequenceOf(id o) {
    if (!o) return nil;
    @try {
        if (DOIsProjectSequence(o)) return o;
        for (NSString *s in @[@"sequence", @"project", @"object", @"representedObject", @"media", @"primaryObject"]) {
            SEL sel = NSSelectorFromString(s);
            if (![o respondsToSelector:sel]) continue;
            id v = ((id (*)(id, SEL))objc_msgSend)(o, sel);
            if (DOIsProjectSequence(v)) return v;
            id inner = DOMsg(v, "sequence");
            if (DOIsProjectSequence(inner)) return inner;
        }
    } @catch (id e) { }
    return nil;
}
static BOOL DOMoveHasProject(id move) {
    NSMutableArray *items = [NSMutableArray array];
    DOCollectItems(move, items, 0);
    for (id it in items) if (DOSequenceOf(it)) return YES;
    return NO;
}
static NSString *DOProjectKey(id pr) {
    id seq = DOMsg(pr, "sequence");
    NSString *sid = DOStr(DOMsg(seq, "mediaIdentifier"), 120);
    if (!sid.length) sid = DOStr(DOMsg(pr, "mediaIdentifier"), 120);
    return sid.length ? sid : [NSString stringWithFormat:@"ptr:%p", pr];
}

#pragma mark - prepareMove hook

static id (*gOrigPrepareMove)(id, SEL, id, id, id, BOOL, BOOL, BOOL, id *) = NULL;
static BOOL gHooked = NO;
static NSMutableArray *gPending = nil;
static int gHookHits = 0;

static NSDictionary *DOCaptureBefore(id move, id to) {
    @try {
        if (!DOMoveHasProject(move)) return nil;
        id lib = DOLibraryFromObject(to) ?: DOLibraryFromObject(move) ?: DOActiveLibrary();
        if (!lib) return nil;
        NSArray *before = DOProjects(lib);
        if (!before) return nil;
        NSMutableSet *keys = [NSMutableSet set];
        for (id pr in before) {
            NSString *k = DOProjectKey(pr);
            if (k.length) [keys addObject:k];
        }
        return @{@"lib": lib, @"keys": keys};
    } @catch (id e) { DOLog(@"capture exception %@", e); return nil; }
}

static void DOPollTask(NSDictionary *pending, int attempt);

static void DOSchedulePoll(NSDictionary *pending, int attempt) {
    if (!pending) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        DOPollTask(pending, attempt);
    });
}

static void DOPollTask(NSDictionary *pending, int attempt) {
    @try {
        NSArray *now = DOProjects(pending[@"lib"]);
        if (!now) { if (attempt < 120) DOSchedulePoll(pending, attempt + 1); return; }
        NSSet *beforeKeys = pending[@"keys"];
        NSMutableArray *fresh = [NSMutableArray array];
        for (id pr in now) {
            NSString *k = DOProjectKey(pr);
            if (k.length && ![beforeKeys containsObject:k]) [fresh addObject:pr];
        }
        if (fresh.count) {
            NSMutableDictionary *p = (NSMutableDictionary *)pending;
            if (!p[@"freshSince"]) p[@"freshSince"] = @(attempt);
            BOOL finished = [p[@"finished"] boolValue];
            int since = attempt - [p[@"freshSince"] intValue];
            if (finished || since >= 8) {
                DOLoadConfig();
                if (!gEnabled) { DOLog(@"duplicate finished but option is off; not opening"); return; }
                id target = fresh.firstObject;
                id seq = DOMsg(target, "sequence");
                if (!seq) { DOLog(@"new project has no sequence"); return; }
                NSString *name = DOStr(DOMsg(seq, "displayName"), 200) ?: @"Duplicate";
                id app = [NSApplication sharedApplication];
                id ec = DOMsg([app delegate], "activeEditorContainer");
                SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
                if (!ec || ![ec respondsToSelector:loadSel]) { DOLog(@"cannot open '%@': no loadEditorForSequence:", name); return; }
                ((void (*)(id, SEL, id))objc_msgSend)(ec, loadSel, seq);
                DOLog(@"opened duplicate '%@' (new projects=%lu, finishedFlag=%d, wait=%d)", name, (unsigned long)fresh.count, (int)finished, since);
                return;
            }
        }
        if (attempt < 120) DOSchedulePoll(pending, attempt + 1);
        else DOLog(@"duplicate poll timeout (no finished flag, fresh=%lu)", (unsigned long)fresh.count);
    } @catch (id e) {
        DOLog(@"poll exception: %@", e);
    }
}

// FFLibraryTask has no NSOperation style isFinished/isCancelled in FCP 13;
// it finishes via -finish: (and cancels via -taskWasCancelled:queuedRequests:).
static void (*gOrigFinish)(id, SEL, id) = NULL;
static BOOL gFinishHooked = NO;
static void DOHookFinish(id self, SEL _cmd, id arg) {
    if (gOrigFinish) gOrigFinish(self, _cmd, arg);
    @try {
        NSValue *ptr = [NSValue valueWithPointer:(__bridge void *)self];
        for (NSMutableDictionary *p in gPending) {
            if ([p[@"taskPtr"] isEqual:ptr]) {
                p[@"finished"] = @YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    DOPollTask(p, 0);
                });
                DOLog(@"duplicate task finish: observed");
                break;
            }
        }
    } @catch (id e) { DOLog(@"finish hook exception: %@", e); }
}
static void DOInstallFinishHook(void) {
    if (gFinishHooked) return;
    @try {
        Class c = objc_getClass("FFLibraryTask");
        if (!c) return;
        SEL sel = NSSelectorFromString(@"finish:");
        Method m = class_getInstanceMethod(c, sel);
        if (!m) return;
        IMP cur = method_getImplementation(m);
        if (cur == (IMP)DOHookFinish) { gFinishHooked = YES; return; }
        gOrigFinish = (void (*)(id, SEL, id))cur;
        method_setImplementation(m, (IMP)DOHookFinish);
        gFinishHooked = YES;
        DOLog(@"finish hook installed");
    } @catch (id e) { DOLog(@"finish hook install exception: %@", e); }
}

static void DOTrackTask(id task, NSDictionary *capture) {
    @try {
        if (!task || !capture) return;
        if (!gPending) gPending = [NSMutableArray array];
        NSMutableDictionary *p = [NSMutableDictionary dictionary];
        p[@"task"] = task;
        p[@"taskPtr"] = [NSValue valueWithPointer:(__bridge void *)task];
        p[@"lib"] = capture[@"lib"];
        p[@"keys"] = capture[@"keys"];
        [gPending addObject:p];
        // retention: remove entry when task object deallocates is overkill; keep latest few
        if (gPending.count > 8) [gPending removeObjectAtIndex:0];
        DOSchedulePoll(p, 0);
    } @catch (id e) { DOLog(@"track exception: %@", e); }
}

static id DOHookPrepareMove(id self, SEL _cmd, id move, id to, id options, BOOL copy, BOOL isSnapshot, BOOL moveLibrary, id *err) {
    DOLoadConfig();
    NSDictionary *capture = nil;
    if (gEnabled && copy && !isSnapshot && !moveLibrary) {
        capture = DOCaptureBefore(move, to);
        if (capture) gHookHits++;
    }
    id task = gOrigPrepareMove(self, _cmd, move, to, options, copy, isSnapshot, moveLibrary, err);
    if (task && capture) {
        id lib = capture[@"lib"];
        DOLog(@"prepareMove copy=1 isSnapshot=0 moveLibrary=0 task=%@ lib=%@ before=%lu", DOStr(task, 120) ?: @"", DOStr(DOMsg(lib, "displayName"), 120) ?: @"?", (unsigned long)[(NSSet *)capture[@"keys"] count]);
        DOTrackTask(task, capture);
    }
    return task;
}

static BOOL DOInstallHook(void) {
    if (gHooked) { DOInstallFinishHook(); return YES; }
    @try {
        Class c = objc_getClass("FFLibraryTask");
        if (!c) return NO;
        SEL sel = NSSelectorFromString(@"prepareMove:to:options:copy:isSnapshot:moveLibrary:error:");
        Method m = class_getClassMethod(c, sel);
        if (!m) return NO;
        IMP cur = method_getImplementation(m);
        if (cur == (IMP)DOHookPrepareMove) { gHooked = YES; return YES; }
        gOrigPrepareMove = (id (*)(id, SEL, id, id, id, BOOL, BOOL, BOOL, id *))cur;
        method_setImplementation(m, (IMP)DOHookPrepareMove);
        gHooked = YES;
        DOLog(@"prepareMove hook installed");
        DOInstallFinishHook();
        return YES;
    } @catch (id e) { DOLog(@"hook install exception: %@", e); return NO; }
}
static void DOScheduleHookInstall(int attempt) {
    if (DOInstallHook()) return;
    if (attempt >= 240) { DOLog(@"hook install gave up"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        DOScheduleHookInstall(attempt + 1);
    });
}

#pragma mark - Menu / RPC

@interface DOController : NSObject
@property (nonatomic, weak) NSMenuItem *item;
+ (instancetype)shared;
- (void)toggle:(NSMenuItem *)sender;
- (void)refresh;
@end
@implementation DOController
+ (instancetype)shared {
    static DOController *c; static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[DOController alloc] init]; });
    return c;
}
- (void)toggle:(NSMenuItem *)sender {
    @try {
        DOLoadConfig();
        gEnabled = !gEnabled;
        DOSaveConfig();
        [self refresh];
        DOLog(@"enabled -> %d", (int)gEnabled);
    } @catch (id e) { DOLog(@"toggle exception %@", e); }
}
- (void)refresh {
    self.item.state = gEnabled ? NSControlStateValueOn : NSControlStateValueOff;
}
@end

static BOOL gMenuInstalled = NO;
static void DOInstallMenu(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ DOInstallMenu(); }); return; }
    if (gMenuInstalled) return;
    @try {
        NSMenu *mainMenu = [NSApp mainMenu];
        NSMenuItem *splicesItem = nil;
        if (mainMenu) for (NSMenuItem *it in mainMenu.itemArray) if ([it.title isEqualToString:@"Splices"]) { splicesItem = it; break; }
        if (!splicesItem || !splicesItem.submenu) {
            static int retries = 0;
            if (++retries <= 240) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ DOInstallMenu(); });
            else DOLog(@"menu install gave up: Splices not found");
            return;
        }
        NSMenu *menu = splicesItem.submenu;
        for (NSMenuItem *it in menu.itemArray) if ([it.title isEqualToString:@"Open Duplicate Project on Cmd-D"]) {
            [DOController shared].item = it; [[DOController shared] refresh]; gMenuInstalled = YES; return;
        }
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Open Duplicate Project on Cmd-D" action:@selector(toggle:) keyEquivalent:@""];
        item.target = [DOController shared];
        [menu addItem:item];
        [DOController shared].item = item;
        [[DOController shared] refresh];
        gMenuInstalled = YES;
        DOLog(@"menu item installed");
    } @catch (id e) { DOLog(@"menu install exception %@", e); }
}

typedef NSDictionary *(^DOHandler)(NSDictionary *);
static void DORegisterRPC(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            void (*reg)(NSString *, DOHandler, NSDictionary *) =
                (void (*)(NSString *, DOHandler, NSDictionary *))dlsym(RTLD_DEFAULT, "SpliceKit_registerPluginMethod");
            if (!reg) return;
            reg(@"duplicateopen.status", ^NSDictionary *(NSDictionary *p) {
                DOLoadConfig();
                return @{@"enabled": @(gEnabled), @"hooked": @(gHooked), @"hookHits": @(gHookHits), @"pending": @(gPending ? gPending.count : 0)};
            }, @{ @"description": @"Debug: Open Duplicate Project state" });
            reg(@"duplicateopen.setEnabled", ^NSDictionary *(NSDictionary *p) {
                DOLoadConfig();
                if (p[@"enabled"] == nil) return @{@"error": @"enabled required"};
                gEnabled = [p[@"enabled"] boolValue];
                DOSaveConfig();
                dispatch_async(dispatch_get_main_queue(), ^{ [[DOController shared] refresh]; });
                return @{@"enabled": @(gEnabled)};
            }, @{ @"description": @"Debug: toggle Open Duplicate Project" });
        });
    });
}

static void DOBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        DOLoadConfig();
        DORegisterRPC();
        dispatch_async(dispatch_get_main_queue(), ^{
            DOInstallMenu();
            if (!DOInstallHook()) DOScheduleHookInstall(0);
        });
    });
}
__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) { (void)api; DOBootstrap(); }
__attribute__((constructor)) static void do_ctor(void) { DOBootstrap(); }
