//
//  WaveformAudioHeight.m — SpliceKit native plugin (v1.1)
//
//  Splices ▸ Audio Waveform:
//    • Full Height for Audio Clips (on/off)
//    • 60 … 95 % height steps
//    • High-Contrast Reference Waveform (on/off)
//
//  Design notes:
//    - No Objective-C exceptions may escape any entry point: FCP treats an
//      uncaught exception in a menu action as fatal. Every action body and
//      every swizzled method is wrapped in @try/@catch and logs failures.
//    - Logging uses plain C stdio (NSFileHandle raises exceptions on failure,
//      which is fatal during early startup inside the sandbox).
//    - Timeline mutations (relayout) are deferred to the next runloop so they
//      never run inside AppKit's menu-tracking teardown.
//

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdio.h>
#import <time.h>
#import <math.h>

// ---------------------------------------------------------------------------
#pragma mark - Paths / logging

static NSString *g_configPath = nil;
static NSString *g_logPath = nil;
static NSMutableDictionary *g_config = nil;

static NSString *SKPluginDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Application Support/SpliceKit/plugins/com.pavel.waveform-audio-height"];
}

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

// ---------------------------------------------------------------------------
#pragma mark - Config

static void SKLoadConfig(void) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:g_configPath];
        NSDictionary *d = nil;
        if (data) d = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![d isKindOfClass:[NSDictionary class]]) d = @{};
        NSMutableDictionary *cfg = [NSMutableDictionary dictionary];
        cfg[@"enabled"] = [d[@"enabled"] isKindOfClass:[NSNumber class]] ? d[@"enabled"] : @YES;
        cfg[@"factor"] = [d[@"factor"] isKindOfClass:[NSNumber class]] ? d[@"factor"] : @0.9;
        cfg[@"referenceContrast"] = [d[@"referenceContrast"] isKindOfClass:[NSNumber class]] ? d[@"referenceContrast"] : @NO;
        cfg[@"mirrored"] = [d[@"mirrored"] isKindOfClass:[NSNumber class]] ? d[@"mirrored"] : @YES;
        cfg[@"contrastBoost"] = [d[@"contrastBoost"] isKindOfClass:[NSNumber class]] ? d[@"contrastBoost"] : @0.22;
        double f = [cfg[@"factor"] doubleValue];
        if (!(f >= 0.2 && f <= 1.0)) cfg[@"factor"] = @0.9;
        g_config = [cfg retain];
    } @catch (NSException *e) {
        g_config = [[@{@"enabled": @YES, @"factor": @0.9, @"referenceContrast": @NO, @"contrastBoost": @0.22} mutableCopy] retain];
    }
}

static void SKSaveConfig(void) {
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:g_config
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:NULL];
        if (data) [data writeToFile:g_configPath atomically:YES];
    } @catch (NSException *e) {
        SKLog(@"save config failed: %@", e.reason);
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Waveform height swizzle

static double (*g_origWaveformHeight)(id, SEL) = NULL;
static BOOL g_heightSwizzled = NO;

static double SKWaveformHeight(id self, SEL _cmd) {
    @try {
        if (g_config && [g_config[@"enabled"] boolValue]) {
            BOOL audioOnly = NO;
            if ([self respondsToSelector:@selector(audioOnly)]) {
                audioOnly = ((BOOL (*)(id, SEL))objc_msgSend)(self, @selector(audioOnly));
            }
            if (audioOnly) {
                CGRect b = ((CGRect (*)(id, SEL))objc_msgSend)(self, @selector(bounds));
                double f = [g_config[@"factor"] doubleValue];
                if (b.size.height > 1.0 && f > 0.05) {
                    // Mirrored mode: keep the waveform layer full height and let the
                    // mirror transform scale the band and centre it in the clip.
                    if ([g_config[@"mirrored"] boolValue]) return b.size.height;
                    return b.size.height * f;
                }
            }
        }
    } @catch (NSException *e) { }
    return g_origWaveformHeight ? g_origWaveformHeight(self, _cmd) : 0.0;
}

static BOOL SKInstallHeightSwizzle(void) {
    if (g_heightSwizzled) return YES;
    Class cls = NSClassFromString(@"PETimelineItemLayer");
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, @selector(waveformHeight));
    if (!m) return NO;
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)SKWaveformHeight) { g_heightSwizzled = YES; return YES; }
    g_origWaveformHeight = (double (*)(id, SEL))cur;
    method_setImplementation(m, (IMP)SKWaveformHeight);
    g_heightSwizzled = YES;
    return YES;
}

// ---------------------------------------------------------------------------
#pragma mark - Mirrored waveform (double-sided, up/down)

// FCP draws the timeline waveform as a transparent bitmap on a plain CALayer
// under FFFilmstripLayer (the cell's audioLayer), amplitude rising from the
// bottom edge. To obtain the usual double-sided wave, scale that bitmap into
// the upper half (baseline at the vertical centre) and draw its vertical
// mirror into the lower half. Only audio-only cells are touched.

static void (*g_origSetContents)(id, SEL, id) = NULL;
static BOOL g_contentsSwizzled = NO;
static BOOL g_inMirrorHook = NO;
static char kMirrorOrigKey;
static int g_mirrorApplied = 0;
static int g_mirrorNoApply = 0;

// Build a mirrored copy of an NSImage (waveform bitmap). Returns retained image.
static NSImage *SKMirroredWaveformImage(NSImage *src) {
    @try {
        if (!src) return nil;
        NSSize sz = src.size;
        if (sz.width < 1.0 || sz.height < 2.0) return nil;
        NSImage *out = [[NSImage alloc] initWithSize:sz];
        if (!out) return nil;
        [out lockFocus];
        [[NSColor clearColor] setFill];
        NSRectFill(NSMakeRect(0, 0, sz.width, sz.height));
        CGFloat factor = 1.0;
        if (g_config && [g_config[@"enabled"] boolValue]) {
            double f = [g_config[@"factor"] doubleValue];
            if (f >= 0.2 && f <= 1.0) factor = (CGFloat)f;
        }
        CGFloat center = sz.height / 2.0;
        CGFloat halfBand = sz.height * factor / 2.0;
        [src drawInRect:NSMakeRect(0, center, sz.width, halfBand) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        NSGraphicsContext *ctx = [NSGraphicsContext currentContext];
        [ctx saveGraphicsState];
        CGContextRef cg = ctx.CGContext;
        CGContextTranslateCTM(cg, 0.0, center);
        CGContextScaleCTM(cg, 1.0, -1.0);
        [src drawInRect:NSMakeRect(0, 0, sz.width, halfBand) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [ctx restoreGraphicsState];
        [out unlockFocus];
        out.template = src.template;
        return out;
    } @catch (NSException *e) {
        SKLog(@"mirror image failed: %@", e.reason);
        return nil;
    }
}

// Build a mirrored copy of a CGImage waveform bitmap. Returns retained image.
static CGImageRef SKMirroredCGImage(CGImageRef src) {
    if (!src) return NULL;
    size_t w = CGImageGetWidth(src), h = CGImageGetHeight(src);
    if (w < 1 || h < 2) return NULL;
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGBitmapInfo bi = kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big;
    CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs, bi);
    if (!ctx) { if (cs) CGColorSpaceRelease(cs); return NULL; }
    CGContextClearRect(ctx, CGRectMake(0, 0, w, h));
    CGFloat factor = 1.0;
    if (g_config && [g_config[@"enabled"] boolValue]) {
        double f = [g_config[@"factor"] doubleValue];
        if (f >= 0.2 && f <= 1.0) factor = (CGFloat)f;
    }
    CGFloat center = h / 2.0;
    CGFloat halfBand = h * factor / 2.0;
    CGContextDrawImage(ctx, CGRectMake(0, center, w, halfBand), src);
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0.0, center);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, halfBand), src);
    CGContextRestoreGState(ctx);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (cs) CGColorSpaceRelease(cs);
    return out;
}

// True when layer is the audio waveform layer of an audio-only filmstrip cell.
static BOOL SKIsAudioWaveformLayer(CALayer *layer) {
    @try {
        CALayer *sup = layer.superlayer;
        if (!sup) return NO;
        Class fsCls = NSClassFromString(@"FFFilmstripLayer");
        if (!fsCls || ![sup isKindOfClass:fsCls]) return NO;
        id cells = nil;
        @try { cells = [sup valueForKey:@"_cellArray"]; } @catch (NSException *e) { cells = nil; }
        if (![cells isKindOfClass:[NSArray class]]) return NO;
        for (id cell in (NSArray *)cells) {
            @try {
                SEL alSel = NSSelectorFromString(@"audioLayer");
                id al = [cell respondsToSelector:alSel] ? ((id (*)(id, SEL))objc_msgSend)(cell, alSel) : nil;
                if (al != (id)layer) continue;
                BOOL audioOnly = NO;
                @try {
                    id v = [cell valueForKey:@"audioOnly"];
                    if ([v isKindOfClass:[NSNumber class]]) audioOnly = [v boolValue];
                } @catch (NSException *e) { }
                if (!audioOnly) return NO;
                return YES;
            } @catch (NSException *e) { }
        }
    } @catch (NSException *e) { }
    return NO;
}

// Transform layer.contents in place (or restore original when off).
static void SKApplyMirrorToWaveformLayer(CALayer *layer, BOOL on) {
    @try {
        if (!layer) return;
        id associated = objc_getAssociatedObject(layer, &kMirrorOrigKey);
        id current = layer.contents;
        if (!on) {
            if (!associated) return;
            if ([associated isKindOfClass:[NSValue class]]) {
                CGImageRef orig = (CGImageRef)[(NSValue *)associated pointerValue];
                if (orig) {
                    if (g_origSetContents) g_origSetContents(layer, NSSelectorFromString(@"setContents:"), (__bridge id)orig);
                    CFRelease(orig);
                }
            } else {
                if (g_origSetContents) g_origSetContents(layer, NSSelectorFromString(@"setContents:"), associated);
            }
            objc_setAssociatedObject(layer, &kMirrorOrigKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        // Mirror source: stored original if already transformed, else current content.
        id source = associated ? associated : current;
        if (!source) return;
        id replaced = nil;
        CGImageRef createdCG = NULL;
        if (associated && associated == current) {
            // Current already equals the original (untransformed).
        }
        // Association may hold NSValue pointer for CGImage originals.
        if ([associated isKindOfClass:[NSValue class]]) source = (__bridge id)(void *)[(NSValue *)associated pointerValue];
        if ([source isKindOfClass:[NSImage class]]) {
            NSImage *m = SKMirroredWaveformImage((NSImage *)source);
            if (m) { replaced = m; }
        } else if (source) {
            CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)source);
            if (tid == CGImageGetTypeID()) {
                CGImageRef m = SKMirroredCGImage((CGImageRef)source);
                if (m) { createdCG = m; replaced = (__bridge id)m; }
            }
        }
        if (!replaced) {
            if (g_mirrorNoApply < 8) { g_mirrorNoApply++; SKLog(@"mirror no-transform contents class=%@", NSStringFromClass([source class])); }
            return;
        }
        if (!associated) {
            // Keep the original alive so we can restore/retransform later.
            if ([source isKindOfClass:[NSImage class]]) {
                objc_setAssociatedObject(layer, &kMirrorOrigKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            } else {
                CGImageRef origCG = (CGImageRef)source;
                if (origCG) { CFRetain(origCG); objc_setAssociatedObject(layer, &kMirrorOrigKey, [NSValue valueWithPointer:origCG], OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            }
        }
        if (g_origSetContents) g_origSetContents(layer, NSSelectorFromString(@"setContents:"), replaced);
        if (createdCG) CFRelease(createdCG);
        if (replaced && [replaced isKindOfClass:[NSImage class]]) [(NSImage *)replaced release];
        if (g_mirrorApplied < 8) { g_mirrorApplied++; SKLog(@"mirror applied contents class=%@", NSStringFromClass([source class])); }
    } @catch (NSException *e) {
        SKLog(@"mirror apply exception: %@", e.reason);
    }
}

static void SKSetContents(id self, SEL _cmd, id contents) {
    id newContents = contents;
    id replacedNS = nil;
    CGImageRef createdCG = NULL;
    @try {
        if (!g_inMirrorHook && g_config && [g_config[@"mirrored"] boolValue] && contents && SKIsAudioWaveformLayer((CALayer *)self)) {
            if (g_mirrorNoApply < 8) { g_mirrorNoApply++; Class oc = object_getClass(contents); SKLog(@"mirror wave layer contents class=%s", oc ? class_getName(oc) : "nil"); }
            if ([contents isKindOfClass:[NSImage class]]) {
                NSImage *m = SKMirroredWaveformImage((NSImage *)contents);
                if (m) { replacedNS = m; newContents = m; }
            } else {
                CFTypeID tid = CFGetTypeID((__bridge CFTypeRef)contents);
                if (tid == CGImageGetTypeID()) {
                    CGImageRef m = SKMirroredCGImage((CGImageRef)contents);
                    if (m) { createdCG = m; newContents = (__bridge id)m; }
                }
            }
            if (newContents != contents) {
                if ([contents isKindOfClass:[NSImage class]]) {
                    objc_setAssociatedObject(self, &kMirrorOrigKey, contents, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                } else {
                    CGImageRef origCG = (CGImageRef)contents;
                    if (origCG) { CFRetain(origCG); objc_setAssociatedObject(self, &kMirrorOrigKey, [NSValue valueWithPointer:origCG], OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
                }
                if (g_mirrorApplied < 8) { g_mirrorApplied++; SKLog(@"mirror setContents class=%@", NSStringFromClass([contents class])); }
            }
        }
    } @catch (NSException *e) {
        SKLog(@"mirror setContents exception: %@", e.reason);
    }
    if (g_origSetContents) g_origSetContents(self, _cmd, newContents);
    if (createdCG) CFRelease(createdCG);
    if (replacedNS) [replacedNS release];
}

static BOOL SKInstallMirrorSwizzle(void) {
    if (g_contentsSwizzled) return YES;
    Class cls = NSClassFromString(@"CALayer");
    if (!cls) return NO;
    SEL sel = NSSelectorFromString(@"setContents:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP cur = method_getImplementation(m);
    if (cur == (IMP)SKSetContents) { g_contentsSwizzled = YES; return YES; }
    g_origSetContents = (void (*)(id, SEL, id))cur;
    method_setImplementation(m, (IMP)SKSetContents);
    g_contentsSwizzled = YES;
    return YES;
}

static NSView *SKTimelineView(void) {
    @try {
        Class appCls = NSClassFromString(@"PEAppController");
        if (appCls) {
            id app = ((id (*)(id, SEL))objc_msgSend)(appCls, NSSelectorFromString(@"appController"));
            id mod = app ? [app valueForKey:@"activeEditorModule"] : nil;
            id tv = mod ? [mod valueForKey:@"timelineView"] : nil;
            if ([tv isKindOfClass:[NSView class]]) return (NSView *)tv;
        }
    } @catch (NSException *e) { }
    return nil;
}

static void SKWalkMirrorLayers(CALayer *layer, BOOL on, int depth, int *changed) {
    if (!layer || depth > 40) return;
    @try {
        if (SKIsAudioWaveformLayer(layer)) {
            BOOL hasOrig = objc_getAssociatedObject(layer, &kMirrorOrigKey) != nil;
            if (on || hasOrig) { SKApplyMirrorToWaveformLayer(layer, on); (*changed)++; }
        }
        for (CALayer *s in [layer.sublayers copy]) SKWalkMirrorLayers(s, on, depth + 1, changed);
    } @catch (NSException *e) { }
}

static void SKRefreshMirroredWaveforms(void) {
    @try {
        if (!g_config) return;
        BOOL on = [g_config[@"mirrored"] boolValue];
        NSView *tv = SKTimelineView();
        if (!tv) { SKLog(@"mirror refresh: no timeline view"); return; }
        int changed = 0;
        SKWalkMirrorLayers(tv.layer, on, 0, &changed);
        SKLog(@"mirror refresh on=%d changed=%d", (int)on, changed);
    } @catch (NSException *e) {
        SKLog(@"mirror refresh exception: %@", e.reason);
    }
}

// ---------------------------------------------------------------------------
#pragma mark - Reference waveform contrast// ---------------------------------------------------------------------------
#pragma mark - Reference waveform contrast

static NSColor *(*g_origRefForBase)(id, SEL, NSColor *) = NULL;
static NSColor *(*g_origRefGetter)(id, SEL) = NULL;
static BOOL g_refSampleLogged = NO;

static NSColor *SKBoostColor(NSColor *c) {
    @try {
        if (![c isKindOfClass:[NSColor class]]) return c;
        NSColor *rgb = [c colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (!rgb) return c;
        CGFloat r = 0, g = 0, b = 0, a = 0;
        [rgb getRed:&r green:&g blue:&b alpha:&a];
        if (!g_refSampleLogged) {
            g_refSampleLogged = YES;
            SKLog(@"ref color sample r=%.3f g=%.3f b=%.3f a=%.3f", r, g, b, a);
        }
        CGFloat na = (a < 1.0) ? 1.0 : a;
        CGFloat k = [g_config[@"contrastBoost"] doubleValue];
        if (!(k > 0.0 && k <= 0.8)) k = 0.22;
        return [NSColor colorWithSRGBRed:r * (1 - k) + k
                                   green:g * (1 - k) + k
                                    blue:b * (1 - k) + k
                                   alpha:na];
    } @catch (NSException *e) { return c; }
}

static NSColor *SKRefForBase(id self, SEL _cmd, NSColor *base) {
    @try {
        NSColor *c = g_origRefForBase ? g_origRefForBase(self, _cmd, base) : nil;
        if (g_config && [g_config[@"referenceContrast"] boolValue]) return SKBoostColor(c);
        return c;
    } @catch (NSException *e) { return nil; }
}

static NSColor *SKRefGetter(id self, SEL _cmd) {
    @try {
        NSColor *c = g_origRefGetter ? g_origRefGetter(self, _cmd) : nil;
        if (g_config && [g_config[@"referenceContrast"] boolValue]) return SKBoostColor(c);
        return c;
    } @catch (NSException *e) { return nil; }
}

static BOOL SKInstallReferenceSwizzles(void) {
    Class cls = NSClassFromString(@"FFRoleColorScheme");
    if (!cls) return NO;
    BOOL any = NO;
    @try {
        Method m1 = class_getInstanceMethod(cls, NSSelectorFromString(@"_referenceWaveformColorForBaseColor:"));
        if (m1) {
            IMP cur = method_getImplementation(m1);
            if (cur != (IMP)SKRefForBase) {
                g_origRefForBase = (NSColor *(*)(id, SEL, NSColor *))cur;
                method_setImplementation(m1, (IMP)SKRefForBase);
            }
            any = YES;
        }
        Method m2 = class_getInstanceMethod(cls, NSSelectorFromString(@"referenceWaveformColor"));
        if (m2) {
            IMP cur = method_getImplementation(m2);
            if (cur != (IMP)SKRefGetter) {
                g_origRefGetter = (NSColor *(*)(id, SEL))cur;
                method_setImplementation(m2, (IMP)SKRefGetter);
            }
            any = YES;
        }
    } @catch (NSException *e) {
        SKLog(@"ref swizzle failed: %@", e.reason);
    }
    return any;
}

// ---------------------------------------------------------------------------
#pragma mark - Relayout

static void SKForceTimelineRelayout(void) {
    @try {
        Class appCls = NSClassFromString(@"PEAppController");
        if (!appCls) return;
        id app = ((id (*)(id, SEL))objc_msgSend)(appCls, NSSelectorFromString(@"appController"));
        if (!app) return;
        id mod = [app valueForKey:@"activeEditorModule"];
        if (!mod) return;
        id tv = [mod valueForKey:@"timelineView"];
        if (!tv) return;
        NSNumber *h = [tv valueForKey:@"itemHeight"];
        if ([h isKindOfClass:[NSNumber class]] && h.doubleValue > 1.0) {
            [tv setValue:@(h.doubleValue + 1.0) forKey:@"itemHeight"];
            [tv setValue:h forKey:@"itemHeight"];
        }
        if ([tv respondsToSelector:NSSelectorFromString(@"reloadData")]) {
            ((void (*)(id, SEL))objc_msgSend)(tv, NSSelectorFromString(@"reloadData"));
        }
    } @catch (NSException *e) {
        SKLog(@"relayout failed: %@ — %@", e.name, e.reason);
    }
}

static void SKScheduleMirrorRefresh(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try { SKRefreshMirroredWaveforms(); } @catch (NSException *e) { }
    });
}

static void SKScheduleRelayout(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { SKForceTimelineRelayout(); } @catch (NSException *e) { }
    });
    SKScheduleMirrorRefresh();
}

// ---------------------------------------------------------------------------
#pragma mark - Menu

static NSArray<NSNumber *> *SKHeightSteps(void) {
    return @[@45, @50, @55, @60, @66, @72, @78, @84, @90, @95];
}

@interface SKWaveformMenuController : NSObject <NSMenuDelegate>
@property (nonatomic, strong) NSMenu *submenu;
@property (nonatomic, strong) NSMenuItem *enabledItem;
@property (nonatomic, strong) NSMenuItem *mirroredItem;
@property (nonatomic, strong) NSMenuItem *contrastItem;
@property (nonatomic, strong) NSArray<NSMenuItem *> *contrastItems;
@property (nonatomic, strong) NSArray<NSMenuItem *> *heightItems;
@end

@implementation SKWaveformMenuController

+ (instancetype)shared {
    static SKWaveformMenuController *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[SKWaveformMenuController alloc] init]; });
    return shared;
}

- (void)toggleEnabled:(NSMenuItem *)sender {
    @try {
        g_config[@"enabled"] = @(![g_config[@"enabled"] boolValue]);
        SKSaveConfig();
        [self refreshState];
        SKLog(@"enabled -> %@", g_config[@"enabled"]);
        SKScheduleRelayout();
    } @catch (NSException *e) {
        SKLog(@"toggleEnabled failed: %@ — %@", e.name, e.reason);
    }
}

- (void)toggleMirrored:(NSMenuItem *)sender {
    @try {
        g_config[@"mirrored"] = @( ![g_config[@"mirrored"] boolValue]);
        SKSaveConfig();
        [self refreshState];
        SKLog(@"mirrored -> %@", g_config[@"mirrored"]);
        SKScheduleRelayout();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { SKRefreshMirroredWaveforms(); } @catch (NSException *e) { }
        });
    } @catch (NSException *e) {
        SKLog(@"toggleMirrored failed: %@ — %@", e.name, e.reason);
    }
}

- (void)selectContrast:(NSMenuItem *)sender {
    @try {
        NSInteger pct = sender.tag;
        if (pct < 0 || pct > 80) return;
        g_config[@"contrastBoost"] = @(pct / 100.0);
        g_config[@"referenceContrast"] = @(pct > 0);
        SKSaveConfig();
        [self refreshState];
        SKLog(@"contrast -> %ld%%", (long)pct);
        SKScheduleRelayout();
    } @catch (NSException *e) {
        SKLog(@"selectContrast failed: %@ — %@", e.name, e.reason);
    }
}

- (void)selectHeight:(NSMenuItem *)sender {
    @try {
        NSInteger pct = sender.tag;
        if (pct < 20 || pct > 100) return;
        g_config[@"factor"] = @(pct / 100.0);
        g_config[@"enabled"] = @YES;
        SKSaveConfig();
        [self refreshState];
        SKLog(@"height -> %ld%%", (long)pct);
        SKScheduleRelayout();
    } @catch (NSException *e) {
        SKLog(@"selectHeight failed: %@ — %@", e.name, e.reason);
    }
}

- (void)refreshState {
    @try {
        self.enabledItem.state = [g_config[@"enabled"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        self.mirroredItem.state = [g_config[@"mirrored"] boolValue] ? NSControlStateValueOn : NSControlStateValueOff;
        NSInteger contrastPct = (NSInteger)llround([g_config[@"contrastBoost"] doubleValue] * 100.0);
        if (![g_config[@"referenceContrast"] boolValue]) contrastPct = 0;
        for (NSMenuItem *it in self.contrastItems) {
            it.state = (it.tag == contrastPct) ? NSControlStateValueOn : NSControlStateValueOff;
        }
        NSInteger current = (NSInteger)llround([g_config[@"factor"] doubleValue] * 100.0);
        for (NSMenuItem *it in self.heightItems) {
            it.state = (it.tag == current) ? NSControlStateValueOn : NSControlStateValueOff;
        }
    } @catch (NSException *e) { }
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    @try { [self refreshState]; } @catch (NSException *e) { }
}

@end

static BOOL SKInstallMenu(void) {
    @try {
        NSMenu *mainMenu = [NSApp mainMenu];
        if (!mainMenu) return NO;
        NSMenuItem *splicesItem = nil;
        for (NSMenuItem *it in mainMenu.itemArray) {
            if ([it.title isEqualToString:@"Splices"]) { splicesItem = it; break; }
        }
        if (!splicesItem || !splicesItem.submenu) return NO;
        NSMenu *splicesMenu = splicesItem.submenu;

        for (NSMenuItem *it in splicesMenu.itemArray) {
            if ([it.title isEqualToString:@"Audio Waveform"]) return YES;
        }

        SKWaveformMenuController *ctl = [SKWaveformMenuController shared];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Audio Waveform"];
        sub.autoenablesItems = NO;
        sub.delegate = ctl;
        ctl.submenu = sub;

        NSMenuItem *enabled = [[NSMenuItem alloc] initWithTitle:@"Full Height for Audio Clips"
                                                         action:@selector(toggleEnabled:)
                                                  keyEquivalent:@""];
        enabled.target = ctl;
        [sub addItem:enabled];
        ctl.enabledItem = enabled;

        NSMenuItem *mirrored = [[NSMenuItem alloc] initWithTitle:@"Mirrored Waveform (up/down)"
                                                          action:@selector(toggleMirrored:)
                                                   keyEquivalent:@""];
        mirrored.target = ctl;
        [sub addItem:mirrored];
        ctl.mirroredItem = mirrored;

        [sub addItem:[NSMenuItem separatorItem]];

        NSMutableArray *heightItems = [NSMutableArray array];
        for (NSNumber *pct in SKHeightSteps()) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ %%", pct]
                                                        action:@selector(selectHeight:)
                                                 keyEquivalent:@""];
            it.tag = pct.integerValue;
            it.target = ctl;
            [sub addItem:it];
            [heightItems addObject:it];
        }
        ctl.heightItems = heightItems;

        [sub addItem:[NSMenuItem separatorItem]];

        NSMenu *contrastMenu = [[NSMenu alloc] initWithTitle:@"Reference Waveform Contrast"];
        contrastMenu.autoenablesItems = NO;
        contrastMenu.delegate = ctl;
        NSMutableArray *contrastItems = [NSMutableArray array];
        for (NSNumber *pct in @[@0, @15, @10, @7, @5, @3, @2, @1]) {
            NSString *title = (pct.integerValue == 0) ? @"Off" : [NSString stringWithFormat:@"%@ %%", pct];
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title
                                                        action:@selector(selectContrast:)
                                                 keyEquivalent:@""];
            it.tag = pct.integerValue;
            it.target = ctl;
            [contrastMenu addItem:it];
            [contrastItems addObject:it];
        }
        ctl.contrastItems = contrastItems;
        NSMenuItem *contrastHolder = [[NSMenuItem alloc] initWithTitle:@"Reference Waveform Contrast"
                                                                action:nil
                                                         keyEquivalent:@""];
        contrastHolder.submenu = contrastMenu;
        [sub addItem:contrastHolder];

        NSMenuItem *holder = [[NSMenuItem alloc] initWithTitle:@"Audio Waveform" action:nil keyEquivalent:@""];
        holder.submenu = sub;
        [splicesMenu addItem:holder];
        [ctl refreshState];
        return YES;
    } @catch (NSException *e) {
        SKLog(@"menu install failed: %@ — %@", e.name, e.reason);
        return NO;
    }
}

static void SKScheduleMenuInstall(int attempt) {
    @try {
        if (SKInstallMenu()) { SKLog(@"menu installed"); return; }
    } @catch (NSException *e) { }
    if (attempt >= 240) { SKLog(@"menu install gave up"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ SKScheduleMenuInstall(attempt + 1); });
}

// ---------------------------------------------------------------------------
#pragma mark - Bootstrap

static void SKBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            NSString *dir = SKPluginDir();
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES attributes:nil error:NULL];
            g_logPath = [[dir stringByAppendingPathComponent:@"plugin.log"] retain];
            g_configPath = [[dir stringByAppendingPathComponent:@"config.json"] retain];

            SKLoadConfig();
            BOOL h = SKInstallHeightSwizzle();
            BOOL r = SKInstallReferenceSwizzles();
            BOOL m = SKInstallMirrorSwizzle();
            SKLog(@"bootstrap enabled=%@ mirrored=%@ factor=%.2f contrast=%@ height=%d ref=%d mirror=%d",
                  g_config[@"enabled"], g_config[@"mirrored"], [g_config[@"factor"] doubleValue],
                  g_config[@"referenceContrast"], h, r, m);

            if (!h || !m) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    @try { if (!h && SKInstallHeightSwizzle()) SKLog(@"height swizzle installed late"); }
                    @catch (NSException *e) { }
                    @try { if (!m && SKInstallMirrorSwizzle()) SKLog(@"mirror swizzle installed late"); }
                    @catch (NSException *e) { }
                });
            }
            dispatch_async(dispatch_get_main_queue(), ^{ SKScheduleMenuInstall(0); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                @try { SKRefreshMirroredWaveforms(); } @catch (NSException *e) { }
            });
        } @catch (NSException *e) {
            NSLog(@"[WaveformAudioHeight] bootstrap failed: %@", e.reason);
        }
    });
}

__attribute__((constructor))
static void SKCtor(void) {
    @try { SKBootstrap(); } @catch (NSException *e) { }
}

void SpliceKitPlugin_init(void *api) {
    @try { SKBootstrap(); } @catch (NSException *e) { }
}
