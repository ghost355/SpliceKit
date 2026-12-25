//
//  BrowserIconColor.m — SpliceKit native plugin
//
//  Browser list mode (FFOrganizerFilmListOutlineView):
//    right-click a clip → Icon Color → pick a fixed palette color / Default.
//  Only the clip-type icon in the displayName cell is tinted; text and row
//  background are untouched. The choice is stored per clip (dataIdentifier /
//  media id) in colors.json next to the plugin.
//
//  No Objective-C exception may escape a hook; everything is @try/@catch'd.
//  All AppKit work is on the main thread.
//

#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <stdio.h>

#pragma mark - Logging / paths

static NSString *BICPluginDir(void) {
    Dl_info info;
    if (dladdr((void *)&BICPluginDir, &info) && info.dli_fname) {
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.browser-icon-color"];
}
static void BICLog(NSString *fmt, ...) {
    @autoreleasepool {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), msg ?: @""];
        FILE *f = fopen([[BICPluginDir() stringByAppendingPathComponent:@"browsericoncolor.log"] fileSystemRepresentation], "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    }
}

#pragma mark - Safe ObjC helpers

static id BICMsg(id o, const char *selName) {
    if (!o) return nil;
    SEL s = sel_registerName(selName);
    if (![o respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, s);
}
static id BICObjMsg(id o, const char *selName) {
    if (!o) return nil;
    SEL s = sel_registerName(selName);
    Method m = class_getInstanceMethod([o class], s);
    if (!m) return nil;
    char ret[8] = {0};
    method_getReturnType(m, ret, sizeof(ret));
    if (ret[0] != '@' && ret[0] != '#') return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, s);
}
static NSString *BICStr(id v) {
    if (!v) return nil;
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    return nil;
}
static NSString *BICClassOf(id o) { return o ? NSStringFromClass([o class]) : @""; }

static BOOL BICIsBrowserOutline(id o) {
    return o && [NSStringFromClass([o class]) isEqualToString:@"FFOrganizerFilmListOutlineView"];
}

static NSOutlineView *BICEnclosingOutline(NSView *v) {
    for (NSView *p = v; p; p = p.superview) {
        if (BICIsBrowserOutline(p)) return (NSOutlineView *)p;
    }
    return nil;
}

#pragma mark - Palette (fixed)

static NSArray<NSDictionary *> *BICPalette(void) {
    static NSArray<NSDictionary *> *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Bright FCP-style label colors, stable in dark and light UI.
        p = @[
            @{@"name": @"Red",    @"r": @0.96, @"g": @0.26, @"b": @0.24},
            @{@"name": @"Orange", @"r": @1.00, @"g": @0.58, @"b": @0.00},
            @{@"name": @"Yellow", @"r": @1.00, @"g": @0.82, @"b": @0.00},
            @{@"name": @"Green",  @"r": @0.20, @"g": @0.78, @"b": @0.35},
            @{@"name": @"Teal",   @"r": @0.00, @"g": @0.68, @"b": @0.71},
            @{@"name": @"Blue",   @"r": @0.20, @"g": @0.52, @"b": @0.96},
            @{@"name": @"Purple", @"r": @0.69, @"g": @0.32, @"b": @0.87},
            @{@"name": @"Pink",   @"r": @1.00, @"g": @0.36, @"b": @0.64},
            @{@"name": @"Gray",   @"r": @0.62, @"g": @0.62, @"b": @0.66},
        ];
    });
    return p;
}
static NSColor *BICColorForIndex(NSInteger idx) {
    NSArray *p = BICPalette();
    if (idx < 1 || idx > (NSInteger)p.count) return nil;
    NSDictionary *d = p[(NSUInteger)(idx - 1)];
    return [NSColor colorWithSRGBRed:[d[@"r"] doubleValue] green:[d[@"g"] doubleValue] blue:[d[@"b"] doubleValue] alpha:1.0];
}
static NSInteger BICMaxIndex(void) { return (NSInteger)BICPalette().count; }

#pragma mark - Persistent per-clip colors

static NSMutableDictionary<NSString *, NSNumber *> *gColors; // identity -> palette index (1..N)
static void BICLoadColors(void) {
    if (gColors) return;
    gColors = [NSMutableDictionary dictionary];
    @try {
        NSData *d = [NSData dataWithContentsOfFile:[BICPluginDir() stringByAppendingPathComponent:@"colors.json"]];
        if (!d) return;
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) return;
        NSInteger maxI = BICMaxIndex();
        for (id k in (NSDictionary *)obj) {
            if (![k isKindOfClass:[NSString class]]) continue;
            id v = ((NSDictionary *)obj)[k];
            NSInteger n = [v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 0;
            if (n >= 1 && n <= maxI) gColors[(NSString *)k] = @(n);
        }
    } @catch (id e) { BICLog(@"load colors exception %@", e); }
}
static void BICSaveColors(void) {
    @try {
        BICLoadColors();
        NSData *d = [NSJSONSerialization dataWithJSONObject:gColors options:NSJSONWritingPrettyPrinted error:nil];
        if (d) [d writeToFile:[BICPluginDir() stringByAppendingPathComponent:@"colors.json"] atomically:YES];
    } @catch (id e) { BICLog(@"save colors exception %@", e); }
}

static id BICUnwrapNode(id item) {
    // NSOutlineView hands us an NSTreeNode; the model node is its representedObject.
    for (int i = 0; i < 4 && item; i++) {
        id ro = BICMsg(item, "representedObject");
        if (!ro || ro == item) break;
        if ([ro isKindOfClass:[NSArray class]] || [ro isKindOfClass:[NSString class]]) break;
        item = ro;
    }
    return item;
}
static BOOL gEnabled = YES;
static BOOL gEnabledLoaded = NO;
static void BICLoadSettings(void) {
    if (gEnabledLoaded) return;
    gEnabledLoaded = YES;
    @try {
        NSData *d = [NSData dataWithContentsOfFile:[BICPluginDir() stringByAppendingPathComponent:@"settings.json"]];
        if (!d) return;
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([obj isKindOfClass:[NSDictionary class]] && ((NSDictionary *)obj)[@"enabled"] != nil) {
            gEnabled = [((NSDictionary *)obj)[@"enabled"] boolValue];
        }
    } @catch (id e) { BICLog(@"load settings exception %@", e); }
}
static void BICSaveSettings(void) {
    @try {
        BICLoadSettings();
        NSData *d = [NSJSONSerialization dataWithJSONObject:@{ @"enabled": @(gEnabled) } options:NSJSONWritingPrettyPrinted error:nil];
        if (d) [d writeToFile:[BICPluginDir() stringByAppendingPathComponent:@"settings.json"] atomically:YES];
    } @catch (id e) { BICLog(@"save settings exception %@", e); }
}

static NSString *BICIdentityForItem(id item) {
    if (!item) return nil;
    @try {
        id node = BICUnwrapNode(item);
        // Stable id: the underlying model object's UUID (FFAnchoredSequence / FFAsset / FFMedia ...).
        // dataIdentifier contains an ephemeral UUID that changes on every FCP launch/reload.
        id nd = BICObjMsg(node, "nodeData");
        id obj = BICObjMsg(nd, "object");
        NSString *oid = BICStr(BICObjMsg(obj, "identifier"));
        NSString *rangeSuffix = @"";
        NSString *did = BICStr(BICMsg(node, "dataIdentifier"));
        if (did.length) {
            NSRange rr = [did rangeOfString:@"-[" options:NSBackwardsSearch];
            if (rr.location != NSNotFound) rangeSuffix = [did substringFromIndex:rr.location];
        }
        if (oid.length) {
            if (rangeSuffix.length) return [NSString stringWithFormat:@"oid:%@%s", oid, rangeSuffix.UTF8String];
            return [@"oid:" stringByAppendingString:oid];
        }
        // Media-file fallback for asset-like nodes without identifier.
        for (id holder in @[ obj ?: [NSNull null], nd ?: [NSNull null], node ?: [NSNull null] ]) {
            if (holder == [NSNull null]) continue;
            for (int i = 0; i < 2; i++) {
                id v = BICObjMsg(holder, i == 0 ? "originalMediaURL" : "URL");
                if ([v isKindOfClass:[NSURL class]]) v = [(NSURL *)v absoluteString];
                NSString *u = BICStr(v);
                if (u.length) return [NSString stringWithFormat:@"url:%@%s", u, rangeSuffix.UTF8String];
            }
        }
        NSString *name = BICStr(BICMsg(node, "displayName"));
        if (!name.length && node != item) name = BICStr(BICMsg(item, "displayName"));
        if (name.length) return [NSString stringWithFormat:@"name:%@%s", name, rangeSuffix.UTF8String];
        if (did.length) return [@"did:" stringByAppendingString:did];
        id ndObj = obj;
        NSString *mid = BICStr(BICObjMsg(ndObj, "mediaIdentifier"));
        if (mid.length) return [@"mid:" stringByAppendingString:mid];
    } @catch (id e) {}
    return [NSString stringWithFormat:@"ptr:%p", item];
}

#pragma mark - Icon tinting

static char kOrigImageKey, kOrigTintKey, kTintedImageKey, kTintedIndexKey;

static void BICSetImage(id iv, NSImage *img) {
    SEL s = sel_registerName("setImage:");
    if (iv && [iv respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(iv, s, img);
}
static void BICSetContentTint(id iv, NSColor *c) {
    SEL s = sel_registerName("setContentTintColor:");
    if (iv && [iv respondsToSelector:s]) ((void (*)(id, SEL, id))objc_msgSend)(iv, s, c);
}
static NSColor *BICGetContentTint(id iv) {
    id v = BICMsg(iv, "contentTintColor");
    return [v isKindOfClass:[NSColor class]] ? (NSColor *)v : nil;
}
static NSImage *BICTintedImage(NSImage *img, NSColor *color) {
    if (!img || !color) return nil;
    @try {
        NSSize sz = img.size;
        if (sz.width < 1 || sz.height < 1) sz = NSMakeSize(16, 16);
        NSImage *out = [[NSImage alloc] initWithSize:sz];
        [out lockFocus];
        [img drawInRect:NSMakeRect(0, 0, sz.width, sz.height) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [color setFill];
        NSRectFillUsingOperation(NSMakeRect(0, 0, sz.width, sz.height), NSCompositingOperationSourceAtop);
        [out unlockFocus];
        out.template = NO;
        return out;
    } @catch (id e) { BICLog(@"tint image exception %@", e); return nil; }
}

static void BICApplyIcon(id cell, id item) {
    @try {
        if (!cell || !item) return;
        id iv = BICMsg(cell, "imageView");
        if (!iv) return;
        NSImage *cur = BICMsg(iv, "image");
        if (![cur isKindOfClass:[NSImage class]]) cur = nil;
        NSImage *ourTinted = objc_getAssociatedObject(iv, &kTintedImageKey);
        BOOL curIsOurs = (ourTinted != nil && cur == ourTinted);

        NSImage *orig = objc_getAssociatedObject(iv, &kOrigImageKey);
        id origTint = objc_getAssociatedObject(iv, &kOrigTintKey);
        if (!curIsOurs) {
            // Fresh cell content from FCP: remember the default image/tint for restore.
            objc_setAssociatedObject(iv, &kOrigImageKey, cur, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(iv, &kOrigTintKey, origTint ?: [NSNull null], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            orig = cur;
            origTint = BICGetContentTint(iv) ?: [NSNull null];
            objc_setAssociatedObject(iv, &kOrigTintKey, origTint, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(iv, &kTintedImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            ourTinted = nil;
        }

        BICLoadColors();
        BICLoadSettings();
        NSString *ident = BICIdentityForItem(item);
        NSInteger idx = (gEnabled && ident) ? [gColors[ident] integerValue] : 0;
        NSColor *color = idx > 0 ? BICColorForIndex(idx) : nil;
        if (!color) {
            BICSetImage(iv, orig);
            BICSetContentTint(iv, [origTint isKindOfClass:[NSNull class]] ? nil : origTint);
            objc_setAssociatedObject(iv, &kTintedImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            objc_setAssociatedObject(iv, &kTintedIndexKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return;
        }
        if (!orig) return;
        // Template icons tint natively; raster icons need a tinted copy.
        BOOL isTemplate = NO;
        @try { isTemplate = orig.isTemplate; } @catch (id e) {}
        if (isTemplate) {
            if (cur != orig) BICSetImage(iv, orig);
            BICSetContentTint(iv, color);
            objc_setAssociatedObject(iv, &kTintedImageKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else {
            NSImage *tinted = nil;
            NSInteger prevIdx = [objc_getAssociatedObject(iv, &kTintedIndexKey) integerValue];
            if (curIsOurs && prevIdx == idx) tinted = cur;
            if (!tinted) tinted = BICTintedImage(orig, color);
            if (tinted) {
                BICSetImage(iv, tinted);
                BICSetContentTint(iv, nil);
                objc_setAssociatedObject(iv, &kTintedImageKey, tinted, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
        objc_setAssociatedObject(iv, &kTintedIndexKey, @(idx), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (id e) { BICLog(@"apply icon exception %@", e); }
}

#pragma mark - Visible refresh

static void BICRefreshOutline(NSOutlineView *ov) {
    @try {
        if (!ov) return;
        NSInteger col = -1;
        for (NSUInteger i = 0; i < ov.tableColumns.count; i++) {
            NSTableColumn *tc = ov.tableColumns[i];
            id ident = BICMsg(tc, "identifier");
            if ([ident isKindOfClass:[NSString class]] && [((NSString *)ident).lowercaseString containsString:@"displayname"]) {
                col = (NSInteger)i; break;
            }
        }
        if (col < 0) col = 0;
        NSInteger rows = ov.numberOfRows;
        for (NSInteger r = 0; r < rows; r++) {
            NSView *cell = [ov viewAtColumn:col row:r makeIfNecessary:NO];
            if (!cell) continue;
            id item = [ov itemAtRow:r];
            if (item) BICApplyIcon(cell, item);
        }
    } @catch (id e) { BICLog(@"refresh outline exception %@", e); }
}
static void BICWalkFindOutlines(NSView *v, NSMutableArray *out, int depth) {
    if (!v || depth > 40) return;
    if (BICIsBrowserOutline(v)) [out addObject:v];
    for (NSView *s in v.subviews) BICWalkFindOutlines(s, out, depth + 1);
}
static NSArray<NSOutlineView *> *BICAllBrowserOutlines(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSWindow *w in [NSApp windows]) BICWalkFindOutlines(w.contentView, out, 0);
    return out;
}
static void BICRefreshVisibleIcons(void) {
    for (NSOutlineView *ov in BICAllBrowserOutlines()) BICRefreshOutline(ov);
}

#pragma mark - Context menu

static NSImage *BICSwatch(NSColor *c) {
    @try {
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(12, 12)];
        [img lockFocus];
        [[NSColor clearColor] setFill];
        NSRectFill(NSMakeRect(0, 0, 12, 12));
        [c setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(1, 1, 10, 10)] fill];
        [img unlockFocus];
        img.template = NO;
        return img;
    } @catch (id e) { return nil; }
}

@interface BICController : NSObject
@property (nonatomic, weak) NSMenuItem *enabledItem;
+ (instancetype)shared;
- (void)pickColor:(NSMenuItem *)sender;
- (void)toggleEnabled:(NSMenuItem *)sender;
- (void)refreshMenuState;
@end
@implementation BICController
+ (instancetype)shared {
    static BICController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[BICController alloc] init]; });
    return c;
}
- (void)toggleEnabled:(NSMenuItem *)sender {
    @try {
        BICLoadSettings();
        gEnabled = !gEnabled;
        BICSaveSettings();
        [self refreshMenuState];
        BICRefreshVisibleIcons();
        BICLog(@"enabled -> %d", (int)gEnabled);
    } @catch (id e) { BICLog(@"toggleEnabled exception %@", e); }
}
- (void)refreshMenuState {
    @try {
        BICLoadSettings();
        if (self.enabledItem) self.enabledItem.state = gEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    } @catch (id e) {}
}
- (void)pickColor:(NSMenuItem *)sender {
    @try {
        NSDictionary *info = [sender.representedObject isKindOfClass:[NSDictionary class]] ? sender.representedObject : nil;
        NSArray *idents = nil;
        if ([info[@"identities"] isKindOfClass:[NSArray class]]) idents = info[@"identities"];
        else if ([info[@"identity"] isKindOfClass:[NSString class]]) idents = @[info[@"identity"]];
        NSInteger idx = [info[@"color"] integerValue];
        if (!idents.count) return;
        BICLoadColors();
        for (NSString *ident in idents) {
            if (![ident isKindOfClass:[NSString class]] || !ident.length) continue;
            if (idx <= 0) [gColors removeObjectForKey:ident];
            else gColors[ident] = @(idx);
        }
        BICSaveColors();
        BICRefreshVisibleIcons();
        BICLog(@"set %lu item(s) -> %ld", (unsigned long)idents.count, (long)idx);
    } @catch (id e) { BICLog(@"pickColor exception %@", e); }
}
@end

static NSMenu *BICBuildColorSubmenu(NSArray<NSString *> *idents) {
    @try {
        BICLoadColors();
        if (!idents.count) return nil;
        // Current color: only if every selected item has the same non-default color.
        NSInteger cur = 0;
        BOOL first = YES;
        for (NSString *ident in idents) {
            NSInteger c = ident.length ? [gColors[ident] integerValue] : 0;
            if (first) { cur = c; first = NO; }
            else if (c != cur) { cur = 0; break; }
        }
        NSMenu *sub = [[NSMenu alloc] initWithTitle:@"Icon Color"];
        sub.autoenablesItems = NO;
        NSMenuItem *def = [[NSMenuItem alloc] initWithTitle:@"Default" action:@selector(pickColor:) keyEquivalent:@""];
        def.target = [BICController shared];
        def.representedObject = @{ @"identities": idents, @"color": @0 };
        def.state = (cur == 0) ? NSControlStateValueOn : NSControlStateValueOff;
        def.enabled = YES;
        [sub addItem:def];
        [sub addItem:[NSMenuItem separatorItem]];
        NSArray *pal = BICPalette();
        for (NSUInteger i = 0; i < pal.count; i++) {
            NSInteger idx = (NSInteger)i + 1;
            NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:pal[i][@"name"] action:@selector(pickColor:) keyEquivalent:@""];
            mi.target = [BICController shared];
            mi.representedObject = @{ @"identities": idents, @"color": @(idx) };
            mi.state = (cur == idx) ? NSControlStateValueOn : NSControlStateValueOff;
            NSColor *c = BICColorForIndex(idx);
            if (c) mi.image = BICSwatch(c);
            mi.enabled = YES;
            [sub addItem:mi];
        }
        return sub;
    } @catch (id e) { BICLog(@"build submenu exception %@", e); return nil; }
}

static NSInteger BICRowForView(NSOutlineView *ov, NSView *view, NSEvent *event) {
    if (!ov) return -1;
    NSInteger row = -1;
    if (view && view != (NSView *)ov) {
        for (NSView *v = view; v && v != (NSView *)ov; v = v.superview) {
            row = [ov rowForView:v];
            if (row >= 0) return row;
        }
    }
    row = ov.clickedRow;
    if (row >= 0) return row;
    if (event) {
        NSPoint pt = [ov convertPoint:event.locationInWindow fromView:nil];
        row = [ov rowAtPoint:pt];
    }
    return row;
}

static NSMenu *BICAppendIconMenu(NSMenu *menu, NSView *view, NSEvent *event) {
    @try {
        BICLoadSettings();
        if (!gEnabled) return menu;
        NSOutlineView *ov = BICIsBrowserOutline(view) ? (NSOutlineView *)view : BICEnclosingOutline(view);
        if (!ov) return menu;
        NSInteger row = BICRowForView(ov, view, event);
        if (row < 0) return menu;
        id item = [ov itemAtRow:row];
        if (!item) return menu;

        // Ctrl/Shift-click selection: apply to all selected rows when the
        // clicked row is inside the selection; otherwise only the clicked row.
        NSMutableArray<NSString *> *idents = [NSMutableArray array];
        NSIndexSet *sel = ov.selectedRowIndexes;
        if (sel && sel.count > 1 && [sel containsIndex:row]) {
            [sel enumerateIndexesUsingBlock:^(NSUInteger r, BOOL *stop) {
                id it = [ov itemAtRow:(NSInteger)r];
                NSString *ident = it ? BICIdentityForItem(it) : nil;
                if (ident.length && ![idents containsObject:ident]) [idents addObject:ident];
            }];
        }
        if (!idents.count) {
            NSString *ident = BICIdentityForItem(item);
            if (ident.length) [idents addObject:ident];
        }
        BICLog(@"menu view=%@ row=%ld selected=%lu idents=%lu", BICClassOf(view), (long)row, (unsigned long)sel.count, (unsigned long)idents.count);
        if (!idents.count) return menu;
        NSMenu *sub = BICBuildColorSubmenu(idents);
        if (!sub) return menu;
        if (!menu) menu = [[NSMenu alloc] initWithTitle:@""];
        // FCP reuses the same context NSMenu object; always replace its submenu
        // with freshly built items, otherwise the first invocation's identities stick.
        NSMenuItem *existing = nil;
        for (NSMenuItem *it in menu.itemArray) if ([it.title isEqualToString:@"Icon Color"]) { existing = it; break; }
        if (existing) {
            existing.submenu = sub;
            return menu;
        }
        [menu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *mi = [[NSMenuItem alloc] initWithTitle:@"Icon Color" action:nil keyEquivalent:@""];
        mi.submenu = sub;
        [menu addItem:mi];
    } @catch (id e) { BICLog(@"append menu exception %@", e); }
    return menu;
}

#pragma mark - Hooks

static IMP gOrigViewForTableColumn = NULL;
static id BICViewForTableColumn(id self, SEL _cmd, id outlineView, id tableColumn, id item) {
    id cell = ((id (*)(id, SEL, id, id, id))gOrigViewForTableColumn)(self, _cmd, outlineView, tableColumn, item);
    @try {
        if (!outlineView || !BICIsBrowserOutline(outlineView)) return cell;
        id ident = BICMsg(tableColumn, "identifier");
        if (![ident isKindOfClass:[NSString class]]) return cell;
        if (![((NSString *)ident).lowercaseString containsString:@"displayname"]) return cell;
        if (!item || !cell) return cell;
        BICApplyIcon(cell, item);
    } @catch (id e) { BICLog(@"viewForTableColumn exception %@", e); }
    return cell;
}

typedef struct { Class cls; IMP orig; } BICMenuHookEntry;
static BICMenuHookEntry gMenuHooks[8];
static int gMenuHookCount = 0;

static id BICMenuForEvent(id self, SEL _cmd, id event) {
    IMP orig = NULL;
    Class c = [self class];
    for (int i = 0; i < gMenuHookCount; i++) if (gMenuHooks[i].cls == c) { orig = gMenuHooks[i].orig; break; }
    if (!orig) orig = method_getImplementation(class_getInstanceMethod(c, _cmd));
    id menu = orig ? ((id (*)(id, SEL, id))orig)(self, _cmd, event) : nil;
    @try {
        if (!BICIsBrowserOutline(self) && !BICEnclosingOutline((NSView *)self)) return menu;
        NSMenu *m = BICAppendIconMenu([menu isKindOfClass:[NSMenu class]] ? (NSMenu *)menu : nil, (NSView *)self, event);
        return m;
    } @catch (id e) { BICLog(@"menuForEvent exception %@", e); }
    return menu;
}

static void BICInstallMenuHook(Class cls) {
    if (!cls) return;
    for (int i = 0; i < gMenuHookCount; i++) if (gMenuHooks[i].cls == cls) return;
    SEL sel = sel_registerName("menuForEvent:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    IMP orig = method_getImplementation(m);
    class_replaceMethod(cls, sel, (IMP)BICMenuForEvent, method_getTypeEncoding(m));
    if (gMenuHookCount < 8) gMenuHooks[gMenuHookCount++] = (BICMenuHookEntry){ cls, orig };
}

static void BICInstallHooksOnce(void) {
    static BOOL done; if (done) return;
    Class vc = objc_getClass("FFOrganizerFilmListViewController");
    SEL vSel = sel_registerName("outlineView:viewForTableColumn:item:");
    if (vc && class_getInstanceMethod(vc, vSel) && !gOrigViewForTableColumn) {
        Method m = class_getInstanceMethod(vc, vSel);
        gOrigViewForTableColumn = method_getImplementation(m);
        class_replaceMethod(vc, vSel, (IMP)BICViewForTableColumn, method_getTypeEncoding(m));
        BICLog(@"hooked viewForTableColumn on %@", NSStringFromClass(vc));
    }
    Class ov = objc_getClass("FFOrganizerFilmListOutlineView");
    if (ov) BICInstallMenuHook(ov);
    Class cell = objc_getClass("FFOrganizerFilmListTableCellView");
    if (cell) BICInstallMenuHook(cell);
    Class tf = objc_getClass("FFOrganizerFilmListTextField");
    if (tf) BICInstallMenuHook(tf);
    BICInstallMenuHook([NSTableRowView class]);
    BICInstallMenuHook([NSImageView class]);
    if (vc && ov && gOrigViewForTableColumn) {
        done = YES;
        // Rows restored by FCP at launch may have been created before the hook
        // existed; apply stored colors to what is already visible.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ BICRefreshVisibleIcons(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ BICRefreshVisibleIcons(); });
    }
}

static void BICScheduleInstall(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        BICInstallHooksOnce();
        if (!gOrigViewForTableColumn) {
            static int tries;
            if (++tries <= 120) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ BICScheduleInstall(); });
            }
        }
    });
}

#pragma mark - Debug RPC

static void BICInstallMenu(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ BICInstallMenu(); }); return; }
    @try {
        NSMenu *mainMenu = [NSApp mainMenu];
        NSMenuItem *splicesItem = nil;
        if (mainMenu) for (NSMenuItem *it in mainMenu.itemArray) {
            if ([it.title isEqualToString:@"Splices"]) { splicesItem = it; break; }
        }
        if (!splicesItem || !splicesItem.submenu) {
            static int retries = 0;
            if (++retries <= 240) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ BICInstallMenu(); });
            } else {
                BICLog(@"menu install gave up: Splices menu not found");
            }
            return;
        }
        NSMenu *menu = splicesItem.submenu;
        NSMenuItem *existing = nil;
        for (NSMenuItem *it in menu.itemArray) if ([it.title isEqualToString:@"Browser Icon Color"]) { existing = it; break; }
        if (!existing) {
            existing = [[NSMenuItem alloc] initWithTitle:@"Browser Icon Color" action:@selector(toggleEnabled:) keyEquivalent:@""];
            existing.target = [BICController shared];
            [menu addItem:existing];
        }
        [BICController shared].enabledItem = existing;
        [[BICController shared] refreshMenuState];
        BICLog(@"menu item installed in Splices");
    } @catch (id e) { BICLog(@"menu install exception %@", e); }
}

static NSDictionary *BICDumpDict(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    @try {
        NSArray *ovs = BICAllBrowserOutlines();
        out[@"outlines"] = @(ovs.count);
        BICLoadSettings();
        out[@"enabled"] = @(gEnabled);
        NSMutableArray *rowsOut = [NSMutableArray array];
        for (NSOutlineView *ov in ovs) {
            NSMutableArray *cols = [NSMutableArray array];
            for (NSTableColumn *tc in ov.tableColumns) cols[[cols count]] = BICStr(BICMsg(tc, "identifier")) ?: @"";
            NSMutableDictionary *od = [NSMutableDictionary dictionary];
            od[@"class"] = BICClassOf(ov);
            od[@"rows"] = @(ov.numberOfRows);
            od[@"cols"] = cols;
            od[@"selected_rows"] = @(ov.selectedRowIndexes.count);
            NSInteger col = -1;
            for (NSUInteger i = 0; i < ov.tableColumns.count; i++) {
                NSTableColumn *tc = ov.tableColumns[i];
                NSString *ident = BICStr(BICMsg(tc, "identifier"));
                if ([ident.lowercaseString containsString:@"displayname"]) { col = (NSInteger)i; break; }
            }
            if (col < 0) col = 0;
            NSMutableArray *rr = [NSMutableArray array];
            NSInteger n = MIN(ov.numberOfRows, (NSInteger)12);
            for (NSInteger r = 0; r < n; r++) {
                id item = [ov itemAtRow:r];
                NSView *cell = [ov viewAtColumn:col row:r makeIfNecessary:NO];
                id iv = BICMsg(cell, "imageView");
                NSImage *im = BICMsg(iv, "image");
                id node = BICUnwrapNode(item);
                NSMutableDictionary *rd = [NSMutableDictionary dictionary];
                rd[@"row"] = @(r);
                rd[@"item_class"] = BICClassOf(item);
                rd[@"node_class"] = BICClassOf(node);
                rd[@"name"] = BICStr(BICMsg(node, "displayName")) ?: BICStr(BICMsg(item, "displayName")) ?: @"";
                rd[@"identity"] = BICIdentityForItem(item) ?: @"";
                rd[@"dataIdentifier"] = BICStr(BICMsg(node, "dataIdentifier")) ?: @"";
                id nd = BICMsg(node, "nodeData");
                rd[@"nodeData_class"] = BICClassOf(nd);
                id ndObj = BICObjMsg(nd, "object");
                rd[@"nd_object_class"] = BICClassOf(ndObj);
                rd[@"nd_object_identifier"] = BICStr(BICObjMsg(ndObj, "identifier")) ?: @"";
                rd[@"nodeData_media_id"] = BICStr(BICObjMsg(nd, "mediaIdentifier")) ?: @"";
                rd[@"isClipNode"] = @(BICMsg(node, "isClipNode") ? [(NSNumber *)BICMsg(node, "isClipNode") boolValue] : NO);
                rd[@"cell_class"] = BICClassOf(cell);
                rd[@"cell_ident"] = BICStr(BICMsg(cell, "identifier")) ?: @"";
                rd[@"imageView_class"] = BICClassOf(iv);
                rd[@"has_image"] = @(im != nil);
                if ([im isKindOfClass:[NSImage class]]) {
                    @try { rd[@"img_template"] = @(im.isTemplate); } @catch (id e) {}
                    rd[@"img_size"] = [NSString stringWithFormat:@"%.0fx%.0f", im.size.width, im.size.height];
                }
                NSColor *tint = BICGetContentTint(iv);
                rd[@"tint"] = tint ? tint.description : @"";
                id applied = objc_getAssociatedObject(iv, &kTintedIndexKey);
                rd[@"applied_color"] = applied ? [applied description] : @"";
                NSImage *origIm = objc_getAssociatedObject(iv, &kOrigImageKey);
                rd[@"image_is_tinted_copy"] = @(im != nil && im != origIm);
                [rr addObject:rd];
                [rowsOut addObject:rd];
            }
            od[@"sample"] = rr;
            out[@"detail"] = od;
        }
        out[@"sample_rows"] = rowsOut;
        out[@"colors"] = [gColors copy] ?: @{};
    } @catch (id e) { out[@"error"] = [NSString stringWithFormat:@"%@", e]; }
    return out;
}

typedef NSDictionary *(^BICHandler)(NSDictionary *);
static void BICRegisterRPC(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            void (*reg)(NSString *, BICHandler, NSDictionary *) =
                (void (*)(NSString *, BICHandler, NSDictionary *))dlsym(RTLD_DEFAULT, "SpliceKit_registerPluginMethod");
            if (!reg) return;
            reg(@"browsericon.dump", ^NSDictionary *(NSDictionary *p) {
                __block NSDictionary *r = nil;
                void (^b)(void) = ^{ BICLoadColors(); r = BICDumpDict(); };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return r ?: @{@"error": @"no dump"};
            }, @{ @"description": @"Debug: inspect browser list outlines" });
            reg(@"browsericon.refresh", ^NSDictionary *(NSDictionary *p) {
                void (^b)(void) = ^{ BICRefreshVisibleIcons(); };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return @{@"status": @"ok"};
            }, @{ @"description": @"Debug: re-apply icon colors to visible list rows" });
            reg(@"browsericon.setColor", ^NSDictionary *(NSDictionary *p) {
                __block NSDictionary *out = nil;
                void (^b)(void) = ^{
                    @try {
                        BICLoadColors();
                        NSString *ident = p[@"identity"];
                        NSInteger idx = [p[@"color"] integerValue];
                        if (![ident isKindOfClass:[NSString class]] || !ident.length) { out = @{@"error": @"identity required"}; return; }
                        if (idx <= 0) [gColors removeObjectForKey:ident]; else gColors[ident] = @(idx);
                        BICSaveColors(); BICRefreshVisibleIcons();
                        out = @{@"status": @"ok", @"identity": ident, @"color": @(idx)};
                    } @catch (id e) { out = @{@"error": [NSString stringWithFormat:@"%@", e]}; }
                };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return out ?: @{@"error": @"no result"};
            }, @{ @"description": @"Debug: set icon color for identity (color 0=default)" });
            reg(@"browsericon.setEnabled", ^NSDictionary *(NSDictionary *p) {
                __block NSDictionary *out = nil;
                void (^b)(void) = ^{
                    @try {
                        BICLoadSettings();
                        if (p[@"enabled"] != nil) { gEnabled = [p[@"enabled"] boolValue]; BICSaveSettings(); }
                        [[BICController shared] refreshMenuState];
                        BICRefreshVisibleIcons();
                        out = @{@"status": @"ok", @"enabled": @(gEnabled)};
                    } @catch (id e) { out = @{@"error": [NSString stringWithFormat:@"%@", e]}; }
                };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return out ?: @{@"error": @"no result"};
            }, @{ @"description": @"Debug: enable/disable icon coloring" });
        });
    });
}

#pragma mark - Bootstrap

static void BICBootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BICLoadColors();
        BICLoadSettings();
        BICRegisterRPC();
        BICScheduleInstall();
        dispatch_async(dispatch_get_main_queue(), ^{
            BICInstallMenu();
            [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                BICRefreshVisibleIcons();
            }];
            // Browser rows restored before the hook/at launch: keep re-applying to
            // visible rows; cheap (visible cells only, tinted images are cached).
            [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
                BICRefreshVisibleIcons();
            }];
        });
    });
}
__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) {
    (void)api;
    BICBootstrap();
}
__attribute__((constructor)) static void bic_ctor(void) {
    BICBootstrap();
}
