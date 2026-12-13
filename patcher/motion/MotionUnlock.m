// MotionUnlock — снимает проверку подписки Creator Studio в Motion 7.
//
// Инжектится не в главный бинарник (его подпись Apple остаётся целой),
// а в Flexo.framework внутри бандла. На старте подменяет три метода:
//
//   +[Flexo isSPVEnabled]                    -> NO
//   +[FFSubscriptionUtils hasActiveLicense_FCP] -> YES
//   +[FFSubscriptionUtils isActionDisabled_FCP:] -> NO
//
// Всё остальное (CloudContent, AppsGen, entitlements) не трогается.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>

static NSString *const kLogPath = @"/tmp/motion_unlock.log";

static void SKLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss";
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], line];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kLogPath];
    if (!fh) {
        [stamped writeToFile:kLogPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    } else {
        [fh seekToEndOfFile];
        [fh writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

static BOOL SKReturnNo(id self, SEL _cmd) { return NO; }
static BOOL SKReturnYes(id self, SEL _cmd) { return YES; }
static BOOL SKReturnNoWithArg(id self, SEL _cmd, id arg) { return NO; }

static BOOL SKReplaceClassMethod(const char *className, const char *selectorName, IMP imp) {
    Class cls = objc_getClass(className);
    if (!cls) return NO;
    SEL sel = sel_registerName(selectorName);
    Method method = class_getClassMethod(cls, sel);
    if (!method) return NO;
    method_setImplementation(method, imp);
    SKLog(@"patched +[%s %s]", className, selectorName);
    return YES;
}

static void SKApplyPatches(const char *reason) {
    SKLog(@"applying patches (%s)", reason);
    SKReplaceClassMethod("Flexo", "isSPVEnabled", (IMP)SKReturnNo);
    SKReplaceClassMethod("FFSubscriptionUtils", "hasActiveLicense_FCP", (IMP)SKReturnYes);
    SKReplaceClassMethod("FFSubscriptionUtils", "isActionDisabled_FCP:", (IMP)SKReturnNoWithArg);
}

__attribute__((constructor))
static void MotionUnlockInit(void) {
    SKLog(@"dylib loaded, pid=%d", (int)getpid());
    SKApplyPatches("constructor");
    // Flexo регистрирует классы позже, чем мы загружаемся: повторяем после запуска.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SKApplyPatches("delayed");
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SKApplyPatches("delayed-5s");
    });
}
