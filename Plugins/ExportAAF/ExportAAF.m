//
//  ExportAAF.m — SpliceKit native plugin
//
//  Splices ▸ Export AAF…
//
//  Exports the active timeline's audio as an AAF package for any DAW:
//    • dry clips from the original media (WAV 48 kHz / 24-bit), with handles
//      (default 15 frames) cut from the source media itself;
//    • one track per role (Dialogue / VO / Effects / MIX …), overlapping clips
//      of the same role spread onto additional tracks ("Dialogue 2", …);
//    • mono / stereo kept as in the source; no empty tracks;
//    • linked WAVs in "<name> Audio/" next to the .aaf.
//
//  The assignment dialog exposes handles length, Skip silent, Embed audio,
//  Use In-Out range, Render video alongside AAF and the video preset (default
//  MP4 Mail). The WAV rendering and AAF authoring are done by a bundled Python
//  helper (export_aaf.py + vendored pyaaf2) spawned with NSTask. Reference video
//  is rendered by FCP's own Share pipeline via the chosen destination/preset.
//
//  Hard rules: no Objective-C exception may escape a menu action or an RPC
//  handler (FCP treats uncaught exceptions as fatal). All model access happens
//  on the main thread. Every returned dictionary must be JSON-safe (finite
//  numbers only) — NSJSONSerialization raises on NaN/Inf.
//

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <math.h>
#import <stdio.h>

__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api);

#pragma mark - Logging

static NSString *EALogPath(void) {
    static NSString *p;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/ExportAAF"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        p = [dir stringByAppendingPathComponent:@"exportaaf.log"];
    });
    return p;
}
static void EALog(NSString *fmt, ...) {
    @autoreleasepool {
        va_list ap; va_start(ap, fmt);
        NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
        va_end(ap);
        NSString *line = [NSString stringWithFormat:@"%.3f %@\n", CFAbsoluteTimeGetCurrent(), msg ?: @""];
        FILE *f = fopen(EALogPath().fileSystemRepresentation, "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    }
}

#pragma mark - Safe runtime helpers

static SEL EASel(const char *s) { return sel_registerName(s); }
static BOOL EAResp(id o, const char *sel) {
    return o && [o respondsToSelector:EASel(sel)];
}
static id EAMsg(id o, const char *sel) {
    SEL s = EASel(sel);
    if (!o || ![o respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(o, s);
}
static BOOL EABool(id o, const char *sel) {
    SEL s = EASel(sel);
    return o && [o respondsToSelector:s] && ((BOOL (*)(id, SEL))objc_msgSend)(o, s);
}
static id EANumSafe(double v) { return isfinite(v) ? @(v) : nil; }
static id EARound(double v) { return isfinite(v) ? @(round(v * 1000000.0) / 1000000.0) : nil; }
static NSString *EAStrTrunc(id o, NSUInteger maxLen) {
    if (!o) return nil;
    if ([o isKindOfClass:[NSString class]]) return maxLen ? [(NSString *)o length] > maxLen ? [(NSString *)o substringToIndex:maxLen] : (NSString *)o : (NSString *)o;
    if ([o isKindOfClass:[NSURL class]]) return [(NSURL *)o absoluteString];
    NSString *d = [o description];
    if (d.length > maxLen && maxLen) d = [[d substringToIndex:maxLen] stringByAppendingString:@"…"];
    return d;
}
static BOOL EACMTimeValid(CMTime t) {
    if (t.timescale <= 0) return NO;
    if (t.flags & (kCMTimeFlags_PositiveInfinity | kCMTimeFlags_NegativeInfinity | kCMTimeFlags_Indefinite)) return NO;
    return isfinite(CMTimeGetSeconds(t));
}
static BOOL EAFetchTime(id o, const char *sel, CMTime *out) {
    SEL s = EASel(sel);
    if (!o || ![o respondsToSelector:s]) return NO;
    CMTime t = ((CMTime (*)(id, SEL))objc_msgSend)(o, s);
    if (!EACMTimeValid(t)) return NO;
    if (out) *out = t;
    return YES;
}
static BOOL EAFetchRange(id o, const char *sel, CMTimeRange *out) {
    SEL s = EASel(sel);
    if (!o || ![o respondsToSelector:s]) return NO;
    CMTimeRange r = ((CMTimeRange (*)(id, SEL))objc_msgSend)(o, s);
    if (!EACMTimeValid(r.start) || !EACMTimeValid(r.duration)) return NO;
    if (out) *out = r;
    return YES;
}

static BOOL EAReadInOutRangeSeconds(double *startSec, double *endSec);
static NSArray<NSString *> *EAVideoPresetNames(void);

#pragma mark - Model helpers (verified selectors only)

static NSArray *EAObjectArray(id o) {
    if (!o) return nil;
    if ([o isKindOfClass:[NSArray class]]) return (NSArray *)o;
    if ([o isKindOfClass:[NSSet class]]) return [(NSSet *)o allObjects];
    if ([o isKindOfClass:[NSOrderedSet class]]) return [(NSOrderedSet *)o array];
    return nil;
}

// anchoredItems is nil on valid FCP 13 objects (project root, gaps); nil means
// "none". anchoredItemsCollection is the fallback (allObjects may be a set).
static NSArray *EAAnchoredItems(id item) {
    if (!item) return @[];
    NSArray *a = EAObjectArray(EAMsg(item, "anchoredItems"));
    if (a) return a;
    id coll = EAMsg(item, "anchoredItemsCollection");
    if (!coll) return @[];
    if (![coll respondsToSelector:EASel("count")]) return @[];
    NSUInteger cnt = ((NSUInteger (*)(id, SEL))objc_msgSend)(coll, EASel("count"));
    if (cnt == 0) return @[];
    id all = EAMsg(coll, "allObjects");
    NSArray *arr = EAObjectArray(all);
    if (arr) return arr ?: @[];
    if ([coll conformsToProtocol:@protocol(NSFastEnumeration)]) {
        NSMutableArray *m = [NSMutableArray array];
        for (id x in coll) { if (x) [m addObject:x]; if (m.count >= cnt) break; }
        return m;
    }
    return @[];
}

static NSArray *EAContainedItems(id item) {
    return EAObjectArray(EAMsg(item, "containedItems")) ?: @[];
}

static BOOL EAIsMediaComponent(id o) {
    return o && [NSStringFromClass([o class]) containsString:@"MediaComponent"];
}
static BOOL EAIsMarker(id o) {
    return o && [NSStringFromClass([o class]) containsString:@"Marker"];
}
static BOOL EAIsTransition(id o) {
    return o && [NSStringFromClass([o class]) containsString:@"Transition"];
}
static BOOL EAIsCollection(id o) {
    return o && [NSStringFromClass([o class]) containsString:@"Collection"];
}

static NSString *EAMainRoleName(id role) {
    if (!role) return @"";
    id main = EAMsg(role, "mainRole");
    NSString *n = EAStrTrunc(EAMsg(main, "displayName"), 80);
    if (!n.length) n = EAStrTrunc(EAMsg(main, "name"), 80);
    if (!n.length) n = EAStrTrunc(EAMsg(role, "displayName"), 80);
    return n ?: @"";
}

static NSDictionary *EARoleInfo(id r) {
    if (!r) return nil;
    @try {
        NSString *disp = EAStrTrunc(EAMsg(r, "displayName"), 100);
        if (![disp isKindOfClass:[NSString class]]) disp = @"";
        NSString *desc = EAStrTrunc(r, 200) ?: @"";
        NSString *mainName = EAMainRoleName(r);
        if (![mainName isKindOfClass:[NSString class]]) mainName = @"";
        BOOL audio = ([desc rangeOfString:@">: A: "].location != NSNotFound ||
                      [desc rangeOfString:@": A: "].location != NSNotFound);
        if (!audio) {
            NSString *low = mainName.lowercaseString ?: @"";
            if (low.length && ![low isEqualToString:@"video"] && ![low isEqualToString:@"titles"] && ![low isEqualToString:@"video role"])
                audio = YES;
        }
        NSString *uuid = EAStrTrunc(EAMsg(r, "uuid"), 80) ?: @"";
        return @{ @"display": disp, @"main": mainName.length ? mainName : @"Other", @"uuid": uuid,
                  @"audio": @(audio), @"desc": desc };
    } @catch (id e) { return nil; }
}

static NSArray *EARoleInfos(id item, BOOL audioOnly) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        for (id r in EAObjectArray(EAMsg(item, "roles")) ?: @[]) {
            NSDictionary *ri = EARoleInfo(r);
            if (!ri) continue;
            if (audioOnly && ![ri[@"audio"] boolValue]) continue;
            [out addObject:ri];
        }
    } @catch (id e) {}
    return out;
}

static NSString *EAURLPathFromValue(id v) {
    if (!v) return nil;
    @try {
        if ([v isKindOfClass:[NSURL class]]) {
            NSURL *u = (NSURL *)v;
            return u.isFileURL ? u.path : u.absoluteString;
        }
        if ([v isKindOfClass:[NSString class]]) {
            NSString *s = (NSString *)v;
            if ([s hasPrefix:@"file://"]) {
                NSURL *u = [NSURL URLWithString:s];
                if (u.path.length) return u.path;
            }
            return s;
        }
        NSString *d = [v description];
        if ([d hasPrefix:@"file://"]) {
            NSURL *u = [NSURL URLWithString:d];
            if (u.path.length) return u.path;
        }
    } @catch (id e) {}
    return nil;
}

static NSString *EASourceURLFromMediaComponent(id leaf) {
    @try {
        id media = EAMsg(leaf, "media");
        NSString *p = EAURLPathFromValue(EAMsg(media, "originalMediaURL"));
        if (p.length) return p;
        for (NSString *repSel in @[@"currentRep", @"originalMediaRep"]) {
            id rep = EAMsg(media, repSel.UTF8String);
            id urls = EAMsg(rep, "fileURLs");
            NSArray *arr = EAObjectArray(urls);
            if (arr.count) {
                p = EAURLPathFromValue(arr.firstObject);
                if (p.length) return p;
            }
        }
        p = EAURLPathFromValue(EAMsg(media, "fileURL"));
        if (p.length) return p;
        p = EAURLPathFromValue(EAMsg(leaf, "originalMediaURL"));
        if (p.length) return p;
        id amr = EAMsg(leaf, "assetMediaReference");
        p = EAURLPathFromValue(EAMsg(amr, "resolvedURL"));
        if (p.length) return p;
        p = EAURLPathFromValue(EAMsg(EAMsg(leaf, "asset"), "originalMediaURL"));
        if (p.length) return p;
    } @catch (id e) {}
    return nil;
}

static NSInteger EALeafChannelIndex(NSString *leafName) {
    if (!leafName.length) return 0;
    NSRange r = [leafName rangeOfString:@" - a" options:NSBackwardsSearch];
    if (r.location == NSNotFound) return 0;
    NSString *tail = [leafName substringFromIndex:r.location + 4];
    NSCharacterSet *nonDigits = [[NSCharacterSet decimalDigitCharacterSet] invertedSet];
    if (!tail.length || [tail rangeOfCharacterFromSet:nonDigits].location != NSNotFound) return 0;
    NSInteger v = tail.integerValue;
    return v > 0 ? v : 0;
}

// Descend a media wrapper collecting audio-bearing media components. Only
// media-component internals are searched (never attached clips/markers).
static void EACollectAudioLeaves(id node, NSMutableArray *out, int depth) {
    if (!node || depth > 8) return;
    @try {
        if (EAIsMediaComponent(node)) {
            if (EAResp(node, "hasAudio") && EABool(node, "hasAudio")) {
                [out addObject:node];
                return;
            }
            for (id c in EAContainedItems(node)) EACollectAudioLeaves(c, out, depth + 1);
            for (id c in EAAnchoredItems(node)) EACollectAudioLeaves(c, out, depth + 1);
            return;
        }
    } @catch (id e) {}
}

#pragma mark - Manifest builder

typedef struct {
    double timelineStart;
    double duration;
    double sourceIn;
} EARangeSecs;

static NSDictionary *EABuildManifestForSequence(id seq, NSInteger handlesFrames, NSString *aafPath, NSString *audioDir, BOOL skipSilent, BOOL embedAudio, BOOL useInOut, double inSec, double outSec) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSMutableArray *clips = [NSMutableArray array];
    NSMutableArray *warnings = [NSMutableArray array];
    NSMutableSet *warnSeen = [NSMutableSet set];
    void (^warn)(NSString *) = ^(NSString *w) {
        if (!w.length) return;
        @synchronized (warnSeen) {
            if (warnings.count >= 200 || [warnSeen containsObject:w]) return;
            [warnSeen addObject:w];
            [warnings addObject:w];
        }
    };

    @try {
        id root = seq ? EAMsg(seq, "primaryObject") : nil;
        if (!seq || !root) {
            out[@"error"] = @"No timeline sequence in Final Cut Pro.";
            return out;
        }
        NSString *seqName = EAStrTrunc(EAMsg(seq, "displayName"), 200);
        if (!seqName.length) seqName = @"Timeline";
        out[@"sequence"] = seqName;

        double fps = 25.0;
        CMTime fd;
        if (EAFetchTime(seq, "frameDuration", &fd) && fd.value > 0) {
            double f = (double)fd.timescale / (double)fd.value;
            if (isfinite(f) && f > 1.0 && f < 240.0) fps = f;
        }
        out[@"fps"] = EARound(fps) ?: @25;

        double durationSec = 0;
        CMTime d;
        if (EAFetchTime(seq, "duration", &d)) durationSec = CMTimeGetSeconds(d);
        if (!(durationSec > 0)) {
            // Fallback (same as SpliceKit timeline.getDetailedState): sum spine item durations.
            id pObj = EAMsg(seq, "primaryObject");
            double sum = 0;
            for (id ci in EAContainedItems(pObj)) {
                CMTime cd;
                if (EAFetchTime(ci, "duration", &cd)) sum += CMTimeGetSeconds(cd);
            }
            if (sum > 0) durationSec = sum;
        }
        if (!(durationSec > 0)) warn(@"Timeline duration unavailable - AAF will end at the last clip.");

        BOOL trim = useInOut;
        double rangeStart = inSec;
        double rangeEnd = outSec;
        if (trim) {
            if (!isfinite(rangeStart) || !isfinite(rangeEnd) || !(rangeEnd > rangeStart + 0.0005)) {
                out[@"error"] = @"In-Out range is empty or invalid.";
                return out;
            }
            if (rangeStart < 0) rangeStart = 0;
            if (durationSec > 0 && rangeStart >= durationSec - 0.0005) {
                out[@"error"] = @"In-Out range starts outside the timeline.";
                return out;
            }
            if (durationSec > 0 && rangeEnd > durationSec) rangeEnd = durationSec;
            if (!(rangeEnd > rangeStart + 0.0005)) {
                out[@"error"] = @"In-Out range is outside the timeline.";
                return out;
            }
            durationSec = rangeEnd - rangeStart;
        }

        NSInteger handles = handlesFrames;
        if (handles < 0) handles = 0;
        if (handles > 250) handles = 250;

        NSMutableSet *seen = [NSMutableSet set];
        __block NSUInteger transitionCount = 0;

        // Walk containers/wrappers. A wrapper is a Collection whose direct
        // contained item is a media component (its video/audio channels).
        // Collections without direct media components are structural storylines.
        void (^strongWalk)(id, int) = nil;
        __block __weak void (^weakWalk)(id, int) = nil;
        strongWalk = ^(id item, int depth) {
            if (!item || depth > 40) return;
            @try {
                if (EAIsMarker(item)) return;
                NSString *key = [NSString stringWithFormat:@"%p", item];
                if ([seen containsObject:key]) return;
                [seen addObject:key];

                if (EAIsTransition(item)) {
                    transitionCount++;
                    return;
                }

                BOOL wrapper = NO;
                if (EAIsCollection(item)) {
                    for (id c in EAContainedItems(item)) {
                        if (EAIsMediaComponent(c)) { wrapper = YES; break; }
                    }
                }

                if (wrapper) {
                    NSMutableArray *leaves = [NSMutableArray array];
                    for (id c in EAContainedItems(item)) EACollectAudioLeaves(c, leaves, 0);

                    NSString *wrapName = EAStrTrunc(EAMsg(item, "displayName"), 200);
                    if (!wrapName.length) wrapName = @"Clip";
                    BOOL playable = EAResp(item, "isPlaybackEnabled") ? EABool(item, "isPlaybackEnabled") : YES;

                    CMTimeRange gsR, clipR, mediaR;
                    BOOL hasGS = EAFetchRange(item, "clippedRangeInGlobalSpace", &gsR);
                    BOOL hasClip = EAFetchRange(item, "clippedRange", &clipR);
                    BOOL hasMedia = EAFetchRange(item, "mediaRange", &mediaR);
                    double gsStart = hasGS ? CMTimeGetSeconds(gsR.start) : NAN;
                    double gsDur = hasGS ? CMTimeGetSeconds(gsR.duration) : NAN;
                    double clipStart = hasClip ? CMTimeGetSeconds(clipR.start) : NAN;
                    double srcDur = hasClip ? CMTimeGetSeconds(clipR.duration) : NAN;
                    // Source time base can start at a timecode (e.g. 3657.5 s in
                    // the clip's media range); the in-point inside the file is
                    // relative to mediaRange.start (verified on FCP 13 audio).
                    double mediaStart = hasMedia ? CMTimeGetSeconds(mediaR.start) : 0.0;
                    if (!isfinite(mediaStart)) mediaStart = 0.0;
                    double srcIn = hasClip ? (clipStart - mediaStart) : NAN;
                    if (isfinite(srcIn) && srcIn < 0 && srcIn > -0.002) srcIn = 0;

                    if (leaves.count) {
                        if (!hasGS || !hasClip || !(gsDur > 0.000001) || !(srcDur > 0.000001)) {
                            warn([NSString stringWithFormat:@"Skipped clip without a valid range: %@", wrapName]);
                        } else if (!playable) {
                            warn([NSString stringWithFormat:@"Skipped disabled (muted) clip: %@", wrapName]);
                        } else if (fabs(gsDur - srcDur) > MAX(0.002, fabs(gsDur) * 0.0005)) {
                            warn([NSString stringWithFormat:@"Skipped retimed/speed-changed clip: %@", wrapName]);
                        } else {
                            double clipStartT = gsStart, clipDurT = gsDur, clipSrcInT = srcIn;
                            BOOL insideRange = YES;
                            if (trim) {
                                double os = MAX(gsStart, rangeStart);
                                double oe = MIN(gsStart + gsDur, rangeEnd);
                                if (oe - os <= 0.0005) {
                                    insideRange = NO;
                                } else {
                                    clipSrcInT = srcIn + (os - gsStart);
                                    clipStartT = os - rangeStart;
                                    clipDurT = oe - os;
                                }
                            }
                            NSMutableArray *wrapAudioRoles = [NSMutableArray array];
                            for (NSDictionary *ri in EARoleInfos(item, YES)) {
                                if (![wrapAudioRoles containsObject:ri[@"main"]]) [wrapAudioRoles addObject:ri[@"main"]];
                            }
                            if (!wrapAudioRoles.count) {
                                // Fallback: main roles of the audio leaves.
                                for (id lf in leaves) {
                                    for (NSDictionary *ri in EARoleInfos(lf, YES)) {
                                        if (![wrapAudioRoles containsObject:ri[@"main"]]) [wrapAudioRoles addObject:ri[@"main"]];
                                    }
                                }
                            }

                            NSInteger leafCount = (NSInteger)leaves.count;
                            NSInteger added = 0;
                            if (insideRange) for (id lf in leaves) {
                                NSString *leafName = EAStrTrunc(EAMsg(lf, "displayName"), 200) ?: @"";
                                NSArray *leafRoles = EARoleInfos(lf, NO);
                                NSDictionary *firstAudio = nil;
                                for (NSDictionary *ri in leafRoles) if ([ri[@"audio"] boolValue]) { firstAudio = ri; break; }
                                if (!firstAudio) firstAudio = leafRoles.firstObject;
                                NSString *leafMain = firstAudio[@"main"] ?: @"";
                                NSString *leafUUID = firstAudio[@"uuid"] ?: @"";

                                NSString *roleName = nil;
                                if (wrapAudioRoles.count == 1) {
                                    roleName = wrapAudioRoles.firstObject;
                                } else if (wrapAudioRoles.count > 1) {
                                    // Prefer a wrapper role matching the leaf role uuid or name.
                                    for (NSDictionary *wi in EARoleInfos(item, YES)) {
                                        if (leafUUID.length && [wi[@"uuid"] isEqualToString:leafUUID]) { roleName = wi[@"main"]; break; }
                                    }
                                    if (!roleName && [wrapAudioRoles containsObject:leafMain]) roleName = leafMain;
                                    if (!roleName) roleName = wrapAudioRoles.firstObject;
                                }
                                if (!roleName.length) roleName = leafMain.length ? leafMain : @"Other";

                                NSString *srcPath = EASourceURLFromMediaComponent(lf);
                                if (!srcPath.length) {
                                    warn([NSString stringWithFormat:@"Skipped clip without a source media URL: %@ (%@)", wrapName, leafName]);
                                    continue;
                                }
                                NSInteger chIdx = EALeafChannelIndex(leafName);
                                NSDictionary *c = @{
                                    @"name": wrapName,
                                    @"leaf_name": leafName,
                                    @"role": roleName,
                                    @"channel_index": @(chIdx),
                                    @"leaf_count": @(leafCount),
                                    @"start": EARound(clipStartT) ?: @0,
                                    @"duration": EARound(clipDurT) ?: @0,
                                    @"source_in": EARound(clipSrcInT) ?: @0,
                                    @"source": srcPath ?: @""
                                };
                                [clips addObject:c];
                                added++;
                            }
                            (void)added;
                            // Also collect connected clips anchored to this wrapper.
                            for (id c in EAAnchoredItems(item)) if (weakWalk) weakWalk(c, depth + 1);
                            return;
                        }
                    }
                    // No usable audio or skipped: still scan anchored connected items.
                    for (id c in EAAnchoredItems(item)) if (weakWalk) weakWalk(c, depth + 1);
                    return;
                }

                // Structural container: contained items + anchored items.
                for (id c in EAContainedItems(item)) if (weakWalk) weakWalk(c, depth + 1);
                for (id c in EAAnchoredItems(item)) if (weakWalk) weakWalk(c, depth + 1);
            } @catch (id e) {
                warn([NSString stringWithFormat:@"Element walk error: %@", EAStrTrunc(e, 120) ?: @""]);
            }
        };
        weakWalk = strongWalk;
        if (strongWalk) strongWalk(root, 0);

        if (transitionCount > 0) {
            warn([NSString stringWithFormat:@"Video transitions/layers are not exported (skipped %lu).", (unsigned long)transitionCount]);
        }
        if (!clips.count) {
            out[@"error"] = trim ? @"No audio clips found in the In-Out range." : @"No audio clips found in the timeline.";
        }

        out[@"use_inout"] = @(trim);
        if (trim) {
            out[@"range_start"] = EARound(rangeStart) ?: @0;
            out[@"range_end"] = EARound(rangeEnd) ?: @0;
        }
        out[@"fps"] = EARound(fps) ?: @25;
        out[@"duration"] = EARound(durationSec) ?: @0;
        out[@"sample_rate"] = @48000;
        out[@"bit_depth"] = @24;
        out[@"handles_frames"] = @(handles);
        out[@"skip_silent"] = @(skipSilent);
        out[@"embed_audio"] = @(embedAudio);
        out[@"aaf_path"] = aafPath ?: @"";
        out[@"audio_dir"] = embedAudio ? @"" : (audioDir ?: @"");
        out[@"clips"] = clips;
        out[@"warnings"] = warnings;
    } @catch (id e) {
        out[@"error"] = [NSString stringWithFormat:@"Manifest build error: %@", EAStrTrunc(e, 200) ?: @"exception"];
    }
    return out;
}

static NSDictionary *EABuildManifest(NSInteger handlesFrames, NSString *aafPath, NSString *audioDir, BOOL skipSilent, BOOL embedAudio, BOOL useInOut, double inSec, double outSec) {
    id (*getTL)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
    id tl = getTL ? getTL() : nil;
    id seq = tl ? EAMsg(tl, "sequence") : nil;
    if (!seq) return @{@"error": @"No active timeline in Final Cut Pro."};
    return EABuildManifestForSequence(seq, handlesFrames, aafPath, audioDir, skipSilent, embedAudio, useInOut, inSec, outSec);
}

#pragma mark - Browser project selection

// Browser list/filmstrip selection returns a project proxy (FFAnchoredSequence
// with an FFAnchoredClip primary object) — not the project's loaded timeline.
// The real sequence with content is available from
// FFLibrary.allSequenceRecords (FFSequenceRecord.sequence); match by name and
// library. Batch export therefore resolves each selected project to that record.
static id EASequenceForProjectProxy(id proxy) {
    if (!proxy) return nil;
    @try {
        NSString *name = EAStrTrunc(EAMsg(proxy, "displayName"), 200);
        if (!name.length) return nil;
        id proxyLib = EAMsg(proxy, "library");
        Class libDoc = objc_getClass("FFLibraryDocument");
        if (!libDoc) return nil;
        SEL copySel = NSSelectorFromString(@"copyActiveLibraries");
        if (![(id)libDoc respondsToSelector:copySel]) return nil;
        id libs = ((id (*)(id, SEL))objc_msgSend)((id)libDoc, copySel);
        NSArray *libArr = EAObjectArray(libs) ?: @[];
        id fallback = nil;
        for (id lib in libArr) {
            NSArray *records = EAObjectArray(EAMsg(lib, "allSequenceRecords")) ?: @[];
            for (id rec in records) {
                NSString *recName = EAStrTrunc(EAMsg(rec, "displayName"), 200);
                if (!recName.length || ![recName isEqualToString:name]) continue;
                id seq = EAMsg(rec, "sequence");
                if (!seq) continue;
                id seqLib = EAMsg(seq, "library");
                if (proxyLib && seqLib && seqLib != proxyLib) continue;
                id primary = EAMsg(seq, "primaryObject");
                NSString *pc = primary ? NSStringFromClass([primary class]) : @"";
                if ([pc containsString:@"Collection"]) return seq;
                if (!fallback) fallback = seq;
            }
        }
        return fallback;
    } @catch (id e) {
        EALog(@"resolve project sequence exception: %@", EAStrTrunc(e, 200) ?: @"");
        return nil;
    }
}

// Projects selected in the browser. FCP exposes the multi-selection through
// FFOrganizerFilmstripModule.selectedItems: an array of FigTimeRangeAndObject
// whose .object is the selected project's FFAnchoredSequence proxy. Clips and
// other item types are ignored — batch export works with projects only.
// Each returned dictionary: name, identifier, sequence (resolved actual
// sequence) or error if it could not be resolved.
static NSArray *EABrowserSelectedProjects(void) {
    NSMutableArray *projects = [NSMutableArray array];
    @try {
        id app = [NSApplication sharedApplication];
        id delegate = EAMsg(app, "delegate");
        id container = EAMsg(delegate, "mediaEventOrganizerContainer");
        id organizer = EAMsg(container, "activeOrganizerModule");
        id filmstrip = EAMsg(organizer, "filmstripModule");
        if (!filmstrip) {
            id bc = EAMsg(delegate, "mediaBrowserContainerModule");
            if (bc) filmstrip = EAMsg(bc, "filmstripModule");
        }
        if (!filmstrip) filmstrip = EAMsg(organizer, "itemsModule");
        NSArray *items = EAObjectArray(EAMsg(filmstrip, "selectedItems"));
        NSMutableSet *seen = [NSMutableSet set];
        for (id item in items ?: @[]) {
            @try {
                id obj = EAMsg(item, "object");
                if (!obj) continue;
                NSString *cn = NSStringFromClass([obj class]) ?: @"";
                if (![cn containsString:@"FFAnchoredSequence"]) continue;
                if (!EAMsg(obj, "project")) continue;
                NSString *ident = EAStrTrunc(EAMsg(obj, "identifier"), 120) ?: @"";
                NSString *name = EAStrTrunc(EAMsg(obj, "displayName"), 200) ?: @"Timeline";
                NSString *key = ident.length ? ident : [NSString stringWithFormat:@"%p", obj];
                if ([seen containsObject:key]) continue;
                [seen addObject:key];
                id realSeq = EASequenceForProjectProxy(obj);
                NSMutableDictionary *d = [NSMutableDictionary dictionary];
                d[@"name"] = name;
                d[@"identifier"] = ident;
                if (realSeq) d[@"sequence"] = realSeq;
                else d[@"error"] = @"Could not resolve the project's timeline sequence";
                [projects addObject:d];
            } @catch (id e) {}
        }
    } @catch (id e) {
        EALog(@"browser selection exception: %@", EAStrTrunc(e, 200) ?: @"");
    }
    return projects;
}

#pragma mark - Helper paths / process

static NSString *EAOwnDirectory(void) {
    Dl_info info;
    if (dladdr((void *)&SpliceKitPlugin_init, &info) && info.dli_fname) {
        return [[NSString stringWithUTF8String:info.dli_fname] stringByDeletingLastPathComponent];
    }
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.export-aaf"];
}

static NSString *EAHelperPath(void) {
    NSArray *dirs = @[ EAOwnDirectory(),
                       [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SpliceKit/plugins/com.pavel.export-aaf"],
                       [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins/com.pavel.export-aaf"] ];
    for (NSString *d in dirs) {
        NSString *p = [d stringByAppendingPathComponent:@"export_aaf.py"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return p;
    }
    return nil;
}

static NSString *EAPythonPath(void) {
    for (NSString *p in @[ @"/opt/homebrew/bin/python3", @"/usr/local/bin/python3", @"/usr/bin/python3" ]) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    }
    return nil;
}

static NSString *EAMimeExtensionForPath(NSString *aafPath) {
    if ([aafPath.pathExtension.lowercaseString isEqualToString:@"aaf"]) return aafPath;
    return [aafPath stringByAppendingPathExtension:@"aaf"];
}

static NSString *EAAudioDirForAAF(NSString *aafPath) {
    NSString *base = [aafPath stringByDeletingPathExtension];
    return [base stringByAppendingString:@" Audio"];
}

// Runs helper synchronously (must NOT be on main). Returns result dict.
static NSDictionary *EARunHelper(NSString *helper, NSString *python, NSString *manifestPath,
                                 NSString *resultPath, NSString *stdoutPath, NSString *stderrPath) {
    @try {
        NSTask *task = [[NSTask alloc] init];
        task.launchPath = python;
        task.arguments = @[ helper, manifestPath, resultPath ];
        NSMutableDictionary *env = [[[NSProcessInfo processInfo] environment] mutableCopy];
        if (!env[@"PATH"]) env[@"PATH"] = @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
        env[@"PYTHONUNBUFFERED"] = @"1";
        task.environment = env;
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createFileAtPath:stdoutPath contents:nil attributes:nil];
        [fm createFileAtPath:stderrPath contents:nil attributes:nil];
        NSFileHandle *fhOut = [NSFileHandle fileHandleForWritingAtPath:stdoutPath];
        NSFileHandle *fhErr = [NSFileHandle fileHandleForWritingAtPath:stderrPath];
        task.standardOutput = fhOut;
        task.standardError = fhErr;
        @try { [task launch]; } @catch (NSException *e) {
            return @{@"error": [NSString stringWithFormat:@"Could not launch python helper: %@", e.reason ?: @"launch failed"]};
        }
        [task waitUntilExit];
        int status = task.terminationStatus;
        @try { [fhOut closeFile]; [fhErr closeFile]; } @catch (id e) {}
        NSData *rd = [NSData dataWithContentsOfFile:resultPath];
        NSDictionary *res = nil;
        if (rd.length) {
            id obj = [NSJSONSerialization JSONObjectWithData:rd options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) res = obj;
        }
        NSString *errText = [NSString stringWithContentsOfFile:stderrPath encoding:NSUTF8StringEncoding error:nil] ?: @"";
        NSString *outText = [NSString stringWithContentsOfFile:stdoutPath encoding:NSUTF8StringEncoding error:nil] ?: @"";
        if (outText.length) EALog(@"helper stdout:\n%@", outText.length > 8000 ? [outText substringFromIndex:outText.length - 8000] : outText);
        if (errText.length) EALog(@"helper stderr:\n%@", errText.length > 8000 ? [errText substringFromIndex:errText.length - 8000] : errText);
        if (status != 0 || !res) {
            NSString *detail = errText.length ? [errText substringFromIndex:(errText.length > 1200 ? errText.length - 1200 : 0)] : @"";
            return @{ @"error": [NSString stringWithFormat:@"Export failed (exit code %d). %@", status, detail],
                      @"stdout": outText ?: @"", @"stderr": errText ?: @"" };
        }
        if (!res[@"status"] || ![res[@"status"] isEqualToString:@"ok"]) {
            if (!res[@"error"]) res = @{@"error": @"Helper did not return an ok status", @"raw": res};
        }
        return res;
    } @catch (id e) {
        return @{@"error": [NSString stringWithFormat:@"Exception while launching helper: %@", EAStrTrunc(e, 200) ?: @""]};
    }
}

static NSString *EASanitizeFileBase(NSString *raw) {
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:*?\"<>|"];
    NSString *n = [[(raw ?: @"Timeline") componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    n = [n stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (!n.length) n = @"Timeline";
    return n;
}

// Writes manifest, runs helper, merges warnings. Must NOT run on main (blocks on NSTask).
static NSDictionary *EARunManifestHelper(NSDictionary *manifest, NSString *aafPath) {
    NSString *helper = EAHelperPath();
    NSString *python = EAPythonPath();
    if (!helper.length) return @{@"error": @"export_aaf.py not found next to ExportAAF plugin."};
    if (!python.length) return @{@"error": @"python3 not found (Homebrew or system)."};

    NSString *uid = NSUUID.UUID.UUIDString;
    NSString *tmp = NSTemporaryDirectory();
    NSString *manifestPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"exportaaf_%@.json", uid]];
    NSString *resultPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"exportaaf_%@_result.json", uid]];
    NSString *stdoutPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"exportaaf_%@_out.txt", uid]];
    NSString *stderrPath = [tmp stringByAppendingPathComponent:[NSString stringWithFormat:@"exportaaf_%@_err.txt", uid]];
    NSError *werr = nil;
    NSData *md = [NSJSONSerialization dataWithJSONObject:manifest options:0 error:&werr];
    if (!md) return @{@"error": [NSString stringWithFormat:@"Could not write manifest: %@", werr.localizedDescription ?: @""]};
    if (![md writeToFile:manifestPath options:NSDataWritingAtomic error:&werr]) {
        return @{@"error": [NSString stringWithFormat:@"Could not write manifest: %@", werr.localizedDescription ?: @""]};
    }
    NSDictionary *res = EARunHelper(helper, python, manifestPath, resultPath, stdoutPath, stderrPath);
    [[NSFileManager defaultManager] removeItemAtPath:manifestPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:resultPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:stdoutPath error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:stderrPath error:nil];
    if (manifest[@"warnings"]) {
        NSMutableArray *all = [NSMutableArray array];
        NSMutableSet *wseen = [NSMutableSet set];
        for (NSArray *src in @[ manifest[@"warnings"] ?: @[], res[@"warnings"] ?: @[] ]) {
            if (![src isKindOfClass:[NSArray class]]) continue;
            for (id w in src) if ([w isKindOfClass:[NSString class]] && ![wseen containsObject:w]) {
                [wseen addObject:w]; [all addObject:w];
            }
        }
        NSMutableDictionary *merged = [res mutableCopy];
        merged[@"warnings"] = all;
        res = merged;
    }
    return res;
}

// Full single export: manifest built on main, helper runs on current (non-main) thread.
static NSDictionary *EAExportBlocking(NSString *aafPath, NSInteger handlesFrames, BOOL skipSilent, BOOL embedAudio) {
    aafPath = EAMimeExtensionForPath(aafPath);
    NSString *audioDir = EAAudioDirForAAF(aafPath);

    __block NSDictionary *manifest = nil;
    void (^build)(void) = ^{ manifest = EABuildManifest(handlesFrames, aafPath, audioDir, skipSilent, embedAudio, NO, 0, 0); };
    if ([NSThread isMainThread]) build(); else dispatch_sync(dispatch_get_main_queue(), build);
    if (manifest[@"error"]) return manifest;
    return EARunManifestHelper(manifest, aafPath);
}

// Batch export of browser-selected projects into outputDir (one AAF per project).
// Builds each manifest on the main thread, then runs the helper on the calling thread.
// progress (optional) is called from the calling thread with a status line.
static NSDictionary *EABatchExportBlocking(NSArray *projects, NSString *outputDir, NSInteger handlesFrames,
                                          BOOL skipSilent, BOOL embedAudio, void (^progress)(NSString *)) {
    if (!projects.count) return @{@"error": @"No projects selected in the browser."};
    if (!outputDir.length) return @{@"error": @"Output folder is required."};
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *dirErr = nil;
    if (![fm createDirectoryAtPath:outputDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
        return @{@"error": [NSString stringWithFormat:@"Cannot create output folder: %@", dirErr.localizedDescription ?: @""]};
    }
    NSMutableArray *files = [NSMutableArray array];
    NSMutableArray *errors = [NSMutableArray array];
    NSMutableSet *usedLower = [NSMutableSet set];
    NSInteger total = (NSInteger)projects.count;
    NSInteger index = 0;
    for (NSDictionary *proj in projects) {
        @autoreleasepool {
            index++;
            id seq = [proj isKindOfClass:[NSDictionary class]] ? proj[@"sequence"] : proj;
            NSString *rawName = [proj isKindOfClass:[NSDictionary class]] ? (proj[@"name"] ?: @"Timeline") : (EAStrTrunc(EAMsg(seq, "displayName"), 200) ?: @"Timeline");
            NSString *base = EASanitizeFileBase(rawName);
            NSString *candidate = base;
            NSInteger suffix = 2;
            while (YES) {
                NSString *lower = candidate.lowercaseString;
                NSString *aafCandidate = [outputDir stringByAppendingPathComponent:[candidate stringByAppendingString:@".aaf"]];
                NSString *audioCandidate = EAAudioDirForAAF(aafCandidate);
                if (![usedLower containsObject:lower] && ![fm fileExistsAtPath:aafCandidate] && ![fm fileExistsAtPath:audioCandidate]) break;
                candidate = [NSString stringWithFormat:@"%@ %ld", base, (long)suffix++];
            }
            [usedLower addObject:candidate.lowercaseString];
            NSString *aafPath = EAMimeExtensionForPath([outputDir stringByAppendingPathComponent:candidate]);
            NSString *audioDir = EAAudioDirForAAF(aafPath);
            if (progress) progress([NSString stringWithFormat:@"Exporting %ld of %ld: %@", (long)index, (long)total, candidate]);

            if (!seq) {
                NSString *err = ([proj isKindOfClass:[NSDictionary class]] ? proj[@"error"] : nil) ?: @"project sequence unavailable";
                [errors addObject:@{ @"name": rawName ?: candidate, @"file": aafPath,
                                     @"error": [NSString stringWithFormat:@"%@", err] }];
                continue;
            }
            __block NSDictionary *manifest = nil;
            void (^build)(void) = ^{ manifest = EABuildManifestForSequence(seq, handlesFrames, aafPath, audioDir, skipSilent, embedAudio, NO, 0, 0); };
            if ([NSThread isMainThread]) build(); else dispatch_sync(dispatch_get_main_queue(), build);
            if (!manifest || manifest[@"error"]) {
                NSString *err = manifest[@"error"] ?: @"manifest unavailable";
                [errors addObject:@{ @"name": rawName ?: candidate, @"file": aafPath,
                                     @"error": [NSString stringWithFormat:@"%@", err] }];
                continue;
            }
            NSDictionary *res = EARunManifestHelper(manifest, aafPath);
            if (!res || res[@"error"]) {
                NSString *err = res[@"error"] ?: @"export failed";
                [errors addObject:@{ @"name": rawName ?: candidate, @"file": aafPath,
                                     @"error": [NSString stringWithFormat:@"%@", err] }];
                continue;
            }
            NSMutableDictionary *f = [NSMutableDictionary dictionary];
            f[@"name"] = rawName ?: candidate;
            f[@"file"] = aafPath;
            f[@"aaf_path"] = res[@"aaf_path"] ?: aafPath;
            if (res[@"aaf_size_bytes"]) f[@"aaf_size_bytes"] = res[@"aaf_size_bytes"];
            if (res[@"clip_count"]) f[@"clip_count"] = res[@"clip_count"];
            if (res[@"skipped_silent"]) f[@"skipped_silent"] = res[@"skipped_silent"];
            if ([res[@"tracks"] isKindOfClass:[NSArray class]]) f[@"track_count"] = @([(NSArray *)res[@"tracks"] count]);
            if ([res[@"warnings"] isKindOfClass:[NSArray class]]) f[@"warning_count"] = @([(NSArray *)res[@"warnings"] count]);
            [files addObject:f];
        }
    }
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"status"] = errors.count ? (files.count ? @"partial" : @"error") : @"ok";
    out[@"output_dir"] = outputDir ?: @"";
    out[@"total"] = @(total);
    out[@"exported"] = @(files.count);
    out[@"failed"] = @(errors.count);
    out[@"files"] = files;
    out[@"errors"] = errors;
    out[@"handles_frames"] = @(handlesFrames);
    out[@"skip_silent"] = @(skipSilent);
    out[@"embed_audio"] = @(embedAudio);
    return out;
}

#pragma mark - In-Out range + video export

static NSView *EAFindTimelineViewRecursive(NSView *v, NSInteger depth) {
    if (!v || depth > 40) return nil;
    if ([NSStringFromClass([v class]) isEqualToString:@"FFProTimelineView"]) return v;
    for (NSView *sub in v.subviews) {
        NSView *hit = EAFindTimelineViewRecursive(sub, depth + 1);
        if (hit) return hit;
    }
    return nil;
}

// Must be called on the main thread. Reads FFProTimelineView.inOutTimeRange.
static BOOL EAReadInOutRangeSeconds(double *startSec, double *endSec) {
    if (![NSThread isMainThread]) return NO;
    @try {
        NSView *tv = nil;
        for (NSWindow *w in [NSApp windows]) {
            if (!w.isVisible) continue;
            NSView *hit = EAFindTimelineViewRecursive(w.contentView, 0);
            if (hit) { tv = hit; break; }
        }
        if (!tv) return NO;
        SEL sel = EASel("inOutTimeRange");
        if (![tv respondsToSelector:sel]) return NO;
        NSMethodSignature *sig = [tv methodSignatureForSelector:sel];
        if (!sig) return NO;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = tv;
        inv.selector = sel;
        [inv invoke];
        CMTimeRange r;
        memset(&r, 0, sizeof(r));
        if (sig.methodReturnLength < sizeof(r)) return NO;
        [inv getReturnValue:&r];
        if (!EACMTimeValid(r.start) || !EACMTimeValid(r.duration)) return NO;
        double st = CMTimeGetSeconds(r.start);
        double du = CMTimeGetSeconds(r.duration);
        if (!isfinite(st) || !isfinite(du) || !(du > 0.0005)) return NO;
        if (startSec) *startSec = st;
        if (endSec) *endSec = st + du;
        return YES;
    } @catch (id e) {
        EALog(@"read inOutTimeRange exception: %@", EAStrTrunc(e, 200) ?: @"");
        return NO;
    }
}

static NSArray<NSString *> *EAVideoPresetNames(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    @try {
        Class sd = objc_getClass("FFShareDestination");
        id ud = EAMsg((id)sd, "userDestinations");
        if (![ud isKindOfClass:[NSArray class]]) return names;
        for (id d in (NSArray *)ud) {
            NSString *cls = NSStringFromClass([d class]);
            BOOL videoDest = [cls containsString:@"FFShareCompressorDestination"] ||
                             [cls containsString:@"FFShareExportMediaDestination"];
            if (!videoDest) continue;
            NSString *n = EAStrTrunc(EAMsg(d, "name"), 120);
            if (!n.length) continue;
            NSString *low = n.lowercaseString;
            if ([low containsString:@"wav"] || [low containsString:@"save current frame"] ||
                [low containsString:@"send frame"] || [low containsString:@"to sound"] ||
                [low containsString:@"xsend motion"]) continue;
            if ([names containsObject:n]) continue;
            [names addObject:n];
        }
    } @catch (id e) {
        EALog(@"video preset list exception: %@", EAStrTrunc(e, 200) ?: @"");
    }
    return names;
}

static NSString *EAVideoExtensionForPreset(NSString *preset) {
    NSString *low = preset.lowercaseString ?: @"";
    if ([low containsString:@"mxf"] || [low containsString:@"efir"]) return @"mxf";
    if ([low containsString:@"mp4"] || [low containsString:@"telegram"] || [low containsString:@"mail"]) return @"mp4";
    return @"mov";
}

static id EAFindShareDestinationNamed(NSString *name) {
    if (!name.length) return nil;
    @try {
        Class sd = objc_getClass("FFShareDestination");
        id ud = EAMsg((id)sd, "userDestinations");
        if (![ud isKindOfClass:[NSArray class]]) return nil;
        for (id d in (NSArray *)ud) {
            NSString *n = EAStrTrunc(EAMsg(d, "name"), 120);
            if ([n isEqualToString:name]) return d;
        }
    } @catch (id e) {
        EALog(@"find share destination exception: %@", EAStrTrunc(e, 200) ?: @"");
    }
    return nil;
}

static NSString *sEAVideoFolder = nil;
static NSURL *sEAVideoFileURL = nil;
static IMP sEAVideoOrigShow = NULL;
static BOOL sEAVideoSwizzleActive = NO;
static BOOL sEAVideoUseInOut = NO;
static double sEAVideoInSec = 0;
static double sEAVideoOutSec = 0;
static double sEAVideoFrameSec = 0.04;

static id EAMakeTimecode(double sec, CMTime frameDur) {
    Class tc = objc_getClass("LKTimecode");
    if (!tc) return nil;
    id obj = [tc alloc];
    SEL initSel = NSSelectorFromString(@"initWithTime:frameDuration:dropFrame:");
    if (![obj respondsToSelector:initSel]) return nil;
    CMTime t = CMTimeMakeWithSeconds(sec, 1000);
    return ((id (*)(id, SEL, CMTime, CMTime, BOOL))objc_msgSend)(obj, initSel, t, frameDur, NO);
}

static void EAVideoShowSharePanel(id self, SEL _cmd, id sources, id dest, id destURL, id parentWindow) {
    EALog(@"[video] showSharePanel sources=%@ dest=%@ srcURL=%@", sources ? @([(NSArray *)sources count]) : @"nil", NSStringFromClass([dest class]), destURL);
    @try {
        id firstSource = [(NSArray *)sources firstObject];
        if (sEAVideoUseInOut && firstSource) {
            @try {
                id target = firstSource;
                if (![target respondsToSelector:NSSelectorFromString(@"setInPoint:outPoint:")] && [target respondsToSelector:@selector(mutableCopy)]) {
                    target = [target mutableCopy];
                }
                if ([target respondsToSelector:NSSelectorFromString(@"setInPoint:outPoint:")]) {
                    double a = sEAVideoInSec;
                    double b = sEAVideoOutSec - sEAVideoFrameSec;
                    if (b < a) b = a;
                    CMTime fd = CMTimeMakeWithSeconds(sEAVideoFrameSec, 1000);
                    id tcIn = EAMakeTimecode(a, fd);
                    id tcOut = EAMakeTimecode(b, fd);
                    if (tcIn && tcOut) {
                        ((void (*)(id, SEL, id, id))objc_msgSend)(target, NSSelectorFromString(@"setInPoint:outPoint:"), tcIn, tcOut);
                        EALog(@"[video] source in/out set %.3f - %.3f (frame %.4f)", a, b, sEAVideoFrameSec);
                    }
                    if (target != firstSource) {
                        NSMutableArray *mod = [(NSArray *)sources mutableCopy];
                        mod[0] = target;
                        sources = mod;
                    }
                } else {
                    EALog(@"[video] source cannot set in/out");
                }
            } @catch (id e) {
                EALog(@"[video] set in/out exception: %@", EAStrTrunc(e, 200) ?: @"");
            }
        }
        BOOL isConsumer = ((BOOL (*)(id, SEL))objc_msgSend)(objc_getClass("Flexo"), NSSelectorFromString(@"isConsumerUI"));
        Class panelClass = isConsumer ? objc_getClass("FFConsumerSharePanel") : objc_getClass("FFSharePanel");
        if (!panelClass) panelClass = objc_getClass("FFBaseSharePanel");
        if (!panelClass) { EALog(@"[video] no share panel class"); return; }
        void *rawError = NULL;
        id panel = nil;
        if (isConsumer) {
            panel = ((id (*)(id, SEL, id, id, void **))objc_msgSend)((id)panelClass,
                NSSelectorFromString(@"sharePanelWithSource:destination:error:"), firstSource, dest, &rawError);
        } else {
            panel = ((id (*)(id, SEL, id, id, void **))objc_msgSend)((id)panelClass,
                NSSelectorFromString(@"sharePanelWithSources:destination:error:"), @[firstSource], dest, &rawError);
        }
        if (!panel) {
            id err = rawError ? (__bridge id)rawError : nil;
            EALog(@"[video] panel creation failed: %@", err ? EAStrTrunc(err, 200) : @"nil");
            return;
        }
        NSURL *folderURL = [NSURL fileURLWithPath:sEAVideoFolder];
        SEL setURLSel = NSSelectorFromString(@"setDestinationURL:");
        if ([panel respondsToSelector:setURLSel]) ((void (*)(id, SEL, id))objc_msgSend)(panel, setURLSel, folderURL);
        SEL setDelegateSel = NSSelectorFromString(@"setDelegate:");
        if ([panel respondsToSelector:setDelegateSel]) ((void (*)(id, SEL, id))objc_msgSend)(panel, setDelegateSel, self);
        NSArray *batches = EAMsg(panel, "batches");
        NSURL *fileURL = sEAVideoFileURL;
        if ([batches isKindOfClass:[NSArray class]]) {
            for (id batch in batches) {
                id jobs = EAMsg(batch, "jobs");
                if (![jobs isKindOfClass:[NSArray class]]) continue;
                for (id job in (NSArray *)jobs) {
                    id targets = EAMsg(job, "targets");
                    if (![targets isKindOfClass:[NSArray class]]) continue;
                    for (id target in (NSArray *)targets) {
                        if ([target respondsToSelector:setURLSel]) ((void (*)(id, SEL, id))objc_msgSend)(target, setURLSel, fileURL);
                    }
                }
            }
        }
        SEL queueSel = NSSelectorFromString(@"queueShareOperationsForBatches:addToTheater:");
        if ([self respondsToSelector:queueSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(self, queueSel, batches, NO);
            EALog(@"[video] queued %lu batch(es)", (unsigned long)(batches ? [(NSArray *)batches count] : 0));
        } else {
            EALog(@"[video] exporter has no queue method");
        }
    } @catch (id e) {
        EALog(@"[video] showSharePanel exception: %@", EAStrTrunc(e, 200) ?: @"");
    }
}

// Must be called on main thread. Starts FCP's native share export for the chosen destination.
static NSDictionary *EAVideoStartQueue(NSString *folder, NSURL *fileURL, NSString *preset, BOOL useInOut, double inSec, double outSec) {
    if (![NSThread isMainThread]) return @{@"error": @"video start must be on main thread"};
    id dest = EAFindShareDestinationNamed(preset);
    if (!dest) return @{@"error": [NSString stringWithFormat:@"Export preset not found: %@", preset]};
    id (*getTL)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
    id tl = getTL ? getTL() : nil;
    if (!tl) return @{@"error": @"No open timeline in Final Cut Pro."};
    id helper = EAMsg(tl, "shareHelper");
    if (!helper) return @{@"error": @"Share helper unavailable."};
    double frameSec = 0.04;
    @try {
        id seq = EAMsg(tl, "sequence");
        CMTime fd;
        if (EAFetchTime(seq, "frameDuration", &fd) && fd.value > 0) {
            double f = (double)fd.timescale / (double)fd.value;
            if (isfinite(f) && f > 1.0 && f < 240.0) frameSec = 1.0 / f;
        }
    } @catch (id e) {}
    sEAVideoUseInOut = useInOut;
    sEAVideoInSec = inSec;
    sEAVideoOutSec = outSec;
    sEAVideoFrameSec = frameSec;
    Class exporterClass = objc_getClass("FFSequenceExporter");
    SEL showSel = NSSelectorFromString(@"showSharePanelWithSources:destination:destinationURL:parentWindow:");
    Method origMethod = exporterClass ? class_getInstanceMethod(exporterClass, showSel) : NULL;
    if (!origMethod) return @{@"error": @"Sequence exporter unavailable."};

    SEL actionSel = NSSelectorFromString(@"action");
    SEL setActionSel = NSSelectorFromString(@"setAction:");
    id origAction = [dest respondsToSelector:actionSel] ? EAMsg(dest, "action") : nil;
    BOOL hasInOutProp = EAResp(dest, "exportInOutRangeOnly") && EAResp(dest, "setExportInOutRangeOnly:");
    BOOL origInOut = hasInOutProp ? EABool(dest, "exportInOutRangeOnly") : NO;

    sEAVideoFolder = [folder copy];
    sEAVideoFileURL = fileURL;
    sEAVideoOrigShow = method_getImplementation(origMethod);
    method_setImplementation(origMethod, (IMP)EAVideoShowSharePanel);
    sEAVideoSwizzleActive = YES;
    @try {
        if ([dest respondsToSelector:setActionSel]) ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, nil);
        if (hasInOutProp) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(dest, NSSelectorFromString(@"setExportInOutRangeOnly:"), useInOut ? YES : NO);
        }
        SEL shareSel = NSSelectorFromString(@"_shareToDestination:isDefault:");
        SEL shareSel2 = NSSelectorFromString(@"shareToDestination:");
        if ([helper respondsToSelector:shareSel]) {
            ((void (*)(id, SEL, id, BOOL))objc_msgSend)(helper, shareSel, dest, NO);
        } else if ([helper respondsToSelector:shareSel2]) {
            ((void (*)(id, SEL, id))objc_msgSend)(helper, shareSel2, dest);
        } else {
            return @{@"error": @"Share destination entry point not available."};
        }
        return @{@"status": @"queued"};
    } @catch (id e) {
        EALog(@"[video] start exception: %@", EAStrTrunc(e, 300) ?: @"");
        return @{@"error": [NSString stringWithFormat:@"Video export failed to start: %@", EAStrTrunc(e, 200) ?: @"exception"]};
    } @finally {
        if (sEAVideoSwizzleActive && sEAVideoOrigShow) {
            method_setImplementation(origMethod, sEAVideoOrigShow);
            sEAVideoSwizzleActive = NO;
            sEAVideoOrigShow = NULL;
        }
        if ([dest respondsToSelector:setActionSel] && origAction) ((void (*)(id, SEL, id))objc_msgSend)(dest, setActionSel, origAction);
        if (hasInOutProp) ((void (*)(id, SEL, BOOL))objc_msgSend)(dest, NSSelectorFromString(@"setExportInOutRangeOnly:"), origInOut);
        sEAVideoUseInOut = NO;
        sEAVideoInSec = 0;
        sEAVideoOutSec = 0;
    }
}

static NSDictionary *EAVideoExportBlocking(NSString *aafPath, NSString *preset, BOOL useInOut, double inSec, double outSec, void (^progress)(NSString *)) {
    if (!preset.length) preset = @"MP4 Mail";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *folder = [aafPath stringByDeletingLastPathComponent];
    NSString *base = [[aafPath lastPathComponent] stringByDeletingPathExtension];
    if (!base.length) base = @"Timeline";
    NSString *ext = EAVideoExtensionForPreset(preset);
    NSString *videoPath = [folder stringByAppendingPathComponent:[base stringByAppendingPathExtension:ext]];
    if ([fm fileExistsAtPath:videoPath]) {
        NSInteger idx = 2;
        while (YES) {
            NSString *cand = [folder stringByAppendingPathComponent:[[NSString stringWithFormat:@"%@ %ld", base, (long)idx] stringByAppendingPathExtension:ext]];
            if (![fm fileExistsAtPath:cand]) { videoPath = cand; break; }
            idx++;
        }
    }
    EALog(@"[video] export preset=%@ inout=%d path=%@", preset, useInOut, videoPath);

    __block NSDictionary *startRes = nil;
    void (^startBlock)(void) = ^{
        startRes = EAVideoStartQueue(folder, [NSURL fileURLWithPath:videoPath], preset, useInOut, inSec, outSec);
    };
    if ([NSThread isMainThread]) startBlock(); else dispatch_sync(dispatch_get_main_queue(), startBlock);
    if (startRes[@"error"]) {
        return @{@"video_error": startRes[@"error"], @"video_preset": preset, @"video_path": videoPath};
    }

    NSTimeInterval t0 = CFAbsoluteTimeGetCurrent();
    NSTimeInterval deadline = t0 + 1800.0;
    NSTimeInterval lastProgress = 0;
    long long lastSize = -1;
    NSTimeInterval stableSince = 0;
    long long finalSize = 0;
    NSString *tmpPrefix = [videoPath.lastPathComponent stringByAppendingString:@".sb-"];
    while (CFAbsoluteTimeGetCurrent() < deadline) {
        @autoreleasepool {
            NSDictionary *attrs = [fm attributesOfItemAtPath:videoPath error:nil];
            long long sz = attrs ? (long long)[attrs fileSize] : 0;
            BOOL tempExists = NO;
            for (NSString *it in [fm contentsOfDirectoryAtPath:folder error:nil]) {
                if ([it hasPrefix:tmpPrefix]) { tempExists = YES; break; }
            }
            NSTimeInterval now = CFAbsoluteTimeGetCurrent();
            if (sz > 0 && !tempExists) {
                if (lastSize == sz) {
                    if (stableSince == 0) stableSince = now;
                    if (now - stableSince >= 0.6) { finalSize = sz; break; }
                } else {
                    lastSize = sz;
                    stableSince = 0;
                }
            } else {
                lastSize = -1;
                stableSince = 0;
            }
            if (progress && now - lastProgress >= 1.0) {
                lastProgress = now;
                progress([NSString stringWithFormat:@"Rendering video (%@)... %.0f s", preset, now - t0]);
            }
        }
        [NSThread sleepForTimeInterval:0.5];
    }
    if (finalSize <= 0) {
        EALog(@"[video] timeout or missing output: %@", videoPath);
        return @{@"video_error": [NSString stringWithFormat:@"Video render did not finish: %@", videoPath], @"video_preset": preset, @"video_path": videoPath};
    }
    EALog(@"[video] done path=%@ size=%lld bytes in %.1f s", videoPath, finalSize, CFAbsoluteTimeGetCurrent() - t0);
    return @{@"video_path": videoPath, @"video_size_bytes": @(finalSize), @"video_preset": preset, @"video_used_inout": @(useInOut)};
}

static NSDictionary *EAExportBlockingFull(NSString *aafPath, NSInteger handlesFrames, BOOL skipSilent, BOOL embedAudio,
                                         BOOL useInOut, BOOL renderVideo, NSString *videoPreset, void (^progress)(NSString *)) {
    aafPath = EAMimeExtensionForPath(aafPath);
    NSString *audioDir = EAAudioDirForAAF(aafPath);
    if (videoPreset.length == 0) videoPreset = @"MP4 Mail";

    __block BOOL hasRange = NO;
    __block double rangeIn = 0, rangeOut = 0;
    if (useInOut) {
        void (^rr)(void) = ^{ hasRange = EAReadInOutRangeSeconds(&rangeIn, &rangeOut); };
        if ([NSThread isMainThread]) rr(); else dispatch_sync(dispatch_get_main_queue(), rr);
        if (!hasRange) return @{@"error": @"Use In-Out range is checked, but no In-Out range is marked on the active timeline."};
    }

    __block NSDictionary *manifest = nil;
    void (^build)(void) = ^{ manifest = EABuildManifest(handlesFrames, aafPath, audioDir, skipSilent, embedAudio, useInOut, rangeIn, rangeOut); };
    if ([NSThread isMainThread]) build(); else dispatch_sync(dispatch_get_main_queue(), build);
    if (manifest[@"error"]) return manifest;

    if (progress) progress(@"Rendering WAV from source media and building AAF...");
    NSDictionary *res = EARunManifestHelper(manifest, aafPath);
    if (!res || res[@"error"]) return res;

    if (renderVideo) {
        if (progress) progress([NSString stringWithFormat:@"Rendering video (%@)...", videoPreset]);
        NSDictionary *vr = EAVideoExportBlocking(aafPath, videoPreset, useInOut, rangeIn, rangeOut, progress);
        NSMutableDictionary *merged = [res mutableCopy];
        if ([vr isKindOfClass:[NSDictionary class]]) [merged addEntriesFromDictionary:vr];
        res = merged;
    }
    return res;
}

#pragma mark - RPC registration

typedef NSDictionary *(^EAHandler)(NSDictionary *params);

static void EARegisterRPC(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            void (*reg)(NSString *, EAHandler, NSDictionary *) =
                (void (*)(NSString *, EAHandler, NSDictionary *))dlsym(RTLD_DEFAULT, "SpliceKit_registerPluginMethod");
            if (!reg) return;
            reg(@"exportaaf.manifest", ^NSDictionary *(NSDictionary *p) {
                @try {
                    NSInteger handles = [p[@"handles_frames"] respondsToSelector:@selector(integerValue)] ? [p[@"handles_frames"] integerValue] : 15;
                    BOOL skipSilent = p[@"skip_silent"] ? [p[@"skip_silent"] boolValue] : YES;
                    BOOL embedAudio = p[@"embed_audio"] ? [p[@"embed_audio"] boolValue] : YES;
                    BOOL useInOut = p[@"use_inout"] ? [p[@"use_inout"] boolValue] : NO;
                    double inSec = 0, outSec = 0;
                    if (useInOut) {
                        __block BOOL hasR = NO;
                        __block double ri = 0, ro = 0;
                        void (^rr)(void) = ^{ hasR = EAReadInOutRangeSeconds(&ri, &ro); };
                        if ([NSThread isMainThread]) rr(); else dispatch_sync(dispatch_get_main_queue(), rr);
                        useInOut = hasR; inSec = ri; outSec = ro;
                    }
                    __block NSDictionary *m = nil;
                    void (^b)(void) = ^{ m = EABuildManifest(handles, p[@"aaf_path"] ?: @"/tmp/Timeline.aaf", p[@"audio_dir"] ?: @"/tmp/Timeline Audio", skipSilent, embedAudio, useInOut, inSec, outSec); };
                    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                    m = m ?: @{@"error": @"no manifest"};
                    if ([NSJSONSerialization isValidJSONObject:m]) return m;
                    return @{@"error": @"manifest is not JSON-safe"};
                } @catch (id e) { return @{@"error": EAStrTrunc(e, 200) ?: @"exception"}; }
            }, @{ @"description": @"Debug: build AAF export manifest for the active timeline" });
            reg(@"exportaaf.run", ^NSDictionary *(NSDictionary *p) {
                @try {
                    NSString *aafPath = p[@"aaf_path"];
                    if (![aafPath isKindOfClass:[NSString class]] || !aafPath.length) {
                        NSString *dir = p[@"output_dir"];
                        if (![dir isKindOfClass:[NSString class]] || !dir.length) return @{@"error": @"aaf_path required"};
                        NSString *fn = [p[@"filename"] isKindOfClass:[NSString class]] ? p[@"filename"] : @"Timeline.aaf";
                        aafPath = [dir stringByAppendingPathComponent:fn];
                    }
                    NSInteger handles = [p[@"handles_frames"] respondsToSelector:@selector(integerValue)] ? [p[@"handles_frames"] integerValue] : 15;
                    BOOL skipSilent = p[@"skip_silent"] ? [p[@"skip_silent"] boolValue] : YES;
                    BOOL embedAudio = p[@"embed_audio"] ? [p[@"embed_audio"] boolValue] : YES;
                    BOOL useInOut = p[@"use_inout"] ? [p[@"use_inout"] boolValue] : NO;
                    BOOL renderVideo = p[@"render_video"] ? [p[@"render_video"] boolValue] : NO;
                    NSString *videoPreset = [p[@"video_preset"] isKindOfClass:[NSString class]] && [(NSString *)p[@"video_preset"] length] ? p[@"video_preset"] : @"MP4 Mail";
                    NSDictionary *r = nil;
                    if ([NSThread isMainThread]) {
                        // Avoid blocking main with a child process: run helper on a global queue and wait.
                        __block NSDictionary *rr = nil;
                        dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ rr = EAExportBlockingFull(aafPath, handles, skipSilent, embedAudio, useInOut, renderVideo, videoPreset, nil); });
                        r = rr;
                    } else {
                        r = EAExportBlockingFull(aafPath, handles, skipSilent, embedAudio, useInOut, renderVideo, videoPreset, nil);
                    }
                    return r ?: @{@"error": @"no result"};
                } @catch (id e) { return @{@"error": EAStrTrunc(e, 200) ?: @"exception"}; }
            }, @{ @"description": @"Export active timeline audio as AAF (params: aaf_path or output_dir/filename; handles_frames)" });
            reg(@"exportaaf.video", ^NSDictionary *(NSDictionary *p) {
                @try {
                    if ([NSThread isMainThread]) return @{@"error": @"exportaaf.video must not run on the main thread"};
                    NSString *aafPath = p[@"aaf_path"];
                    if (![aafPath isKindOfClass:[NSString class]] || !aafPath.length) {
                        NSString *dir = p[@"output_dir"];
                        if (![dir isKindOfClass:[NSString class]] || !dir.length) return @{@"error": @"aaf_path or output_dir required"};
                        NSString *fn = [p[@"filename"] isKindOfClass:[NSString class]] ? p[@"filename"] : @"Timeline.aaf";
                        aafPath = [dir stringByAppendingPathComponent:fn];
                    }
                    aafPath = EAMimeExtensionForPath(aafPath);
                    NSString *preset = [p[@"preset"] isKindOfClass:[NSString class]] && [(NSString *)p[@"preset"] length] ? p[@"preset"] : @"MP4 Mail";
                    BOOL useInOut = p[@"use_inout"] ? [p[@"use_inout"] boolValue] : NO;
                    double ri = 0, ro = 0;
                    if (useInOut) {
                        __block BOOL hasR = NO; __block double a = 0, b = 0;
                        void (^rr)(void) = ^{ hasR = EAReadInOutRangeSeconds(&a, &b); };
                        dispatch_sync(dispatch_get_main_queue(), rr);
                        if (!hasR) return @{@"error": @"No In-Out range marked on the active timeline."};
                        ri = a; ro = b;
                    }
                    NSDictionary *r = EAVideoExportBlocking(aafPath, preset, useInOut, ri, ro, nil);
                    return r ?: @{@"error": @"no video result"};
                } @catch (id e) { return @{@"error": EAStrTrunc(e, 200) ?: @"exception"}; }
            }, @{ @"description": @"Debug: render video with an FCP share preset (params: aaf_path/output_dir, preset, use_inout)" });
            reg(@"exportaaf.selected", ^NSDictionary *(NSDictionary *p) {
                __block NSDictionary *out = nil;
                void (^b)(void) = ^{
                    @try {
                        NSArray *projects = EABrowserSelectedProjects();
                        NSMutableArray *list = [NSMutableArray array];
                        for (NSDictionary *proj in projects) {
                            NSMutableDictionary *d = [NSMutableDictionary dictionary];
                            d[@"name"] = proj[@"name"] ?: @"";
                            d[@"identifier"] = proj[@"identifier"] ?: @"";
                            d[@"resolved"] = @(proj[@"sequence"] != nil);
                            if (proj[@"error"]) d[@"error"] = proj[@"error"];
                            [list addObject:d];
                        }
                        out = @{ @"count": @(list.count), @"projects": list };
                    } @catch (id e) { out = @{@"error": EAStrTrunc(e, 200) ?: @"exception"}; }
                };
                if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
                return out ?: @{@"error": @"no result"};
            }, @{ @"description": @"Debug: projects currently selected in the browser" });
            reg(@"exportaaf.batch", ^NSDictionary *(NSDictionary *p) {
                @try {
                    if ([NSThread isMainThread]) return @{@"error": @"exportaaf.batch must not be called on the main thread"};
                    NSString *outDir = p[@"output_dir"];
                    if (![outDir isKindOfClass:[NSString class]] || !outDir.length) return @{@"error": @"output_dir required"};
                    NSInteger handles = [p[@"handles_frames"] respondsToSelector:@selector(integerValue)] ? [p[@"handles_frames"] integerValue] : 15;
                    BOOL skipSilent = p[@"skip_silent"] ? [p[@"skip_silent"] boolValue] : YES;
                    BOOL embedAudio = p[@"embed_audio"] ? [p[@"embed_audio"] boolValue] : YES;
                    __block NSArray *projects = nil;
                    void (^sel)(void) = ^{ projects = EABrowserSelectedProjects(); };
                    dispatch_sync(dispatch_get_main_queue(), sel);
                    if (!projects.count) return @{@"error": @"No projects selected in the browser."};
                    NSDictionary *r = EABatchExportBlocking(projects, outDir, handles, skipSilent, embedAudio, nil);
                    return r ?: @{@"error": @"no result"};
                } @catch (id e) { return @{@"error": EAStrTrunc(e, 200) ?: @"exception"}; }
            }, @{ @"description": @"Batch export browser-selected projects to output_dir as AAFs" });
        });
    });
}

#pragma mark - UI

@interface EAExportController : NSObject
+ (instancetype)shared;
- (void)menuAction:(id)sender;
- (void)runInteractive;
- (void)runBatchInteractive:(NSArray *)projects;
- (void)startExportToPath:(NSString *)aafPath handles:(NSInteger)frames skipSilent:(BOOL)skipSilent embedAudio:(BOOL)embedAudio useInOut:(BOOL)useInOut renderVideo:(BOOL)renderVideo videoPreset:(NSString *)videoPreset;
- (void)startBatchToDir:(NSString *)outputDir projects:(NSArray *)projects handles:(NSInteger)frames skipSilent:(BOOL)skipSilent embedAudio:(BOOL)embedAudio;
@end

static NSPanel *gProgressPanel = nil;
static NSTextField *gProgressLabel = nil;

static void EAShowProgress(NSString *text) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ EAShowProgress(text); }); return; }
    if (!gProgressPanel) {
        gProgressPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 96)
                                                     styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow)
                                                       backing:NSBackingStoreBuffered defer:NO];
        gProgressPanel.title = @"Export AAF";
        gProgressPanel.level = NSFloatingWindowLevel;
        gProgressPanel.hidesOnDeactivate = NO;
        gProgressPanel.releasedWhenClosed = NO;
        NSProgressIndicator *sp = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 54, 24, 24)];
        sp.style = NSProgressIndicatorStyleSpinning;
        sp.usesThreadedAnimation = YES;
        [sp startAnimation:nil];
        [gProgressPanel.contentView addSubview:sp];
        gProgressLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(54, 20, 306, 56)];
        gProgressLabel.bezeled = NO; gProgressLabel.drawsBackground = NO; gProgressLabel.editable = NO; gProgressLabel.selectable = NO;
        gProgressLabel.usesSingleLineMode = NO;
        gProgressLabel.lineBreakMode = NSLineBreakByWordWrapping;
        gProgressLabel.font = [NSFont systemFontOfSize:12];
        gProgressLabel.stringValue = text ?: @"Rendering WAV and building AAF...";
        [gProgressPanel.contentView addSubview:gProgressLabel];
        [gProgressPanel center];
    } else {
        gProgressLabel.stringValue = text ?: @"Rendering WAV and building AAF...";
    }
    [gProgressPanel orderFrontRegardless];
}
static void EAHideProgress(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ EAHideProgress(); }); return; }
    if (gProgressPanel) [gProgressPanel orderOut:nil];
}

static void EAShowResultAlert(NSDictionary *res, NSString *aafPath) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ EAShowResultAlert(res, aafPath); }); return; }
    NSAlert *alert = [[NSAlert alloc] init];
    if (res[@"error"]) {
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"Export AAF failed";
        alert.informativeText = [NSString stringWithFormat:@"%@", res[@"error"]];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    alert.messageText = @"AAF ready";
    NSMutableString *info = [NSMutableString string];
    NSString *outPath = res[@"aaf_path"] ?: aafPath ?: @"";
    if (res[@"aaf_size_bytes"]) [info appendFormat:@"File: %@ (%.2f MB)\n", outPath, [res[@"aaf_size_bytes"] doubleValue] / 1048576.0];
    else [info appendFormat:@"File: %@\n", outPath];
    if ([res[@"embedded"] boolValue]) [info appendFormat:@"Audio: embedded PCM in AAF\n"];
    else [info appendFormat:@"Audio: %@\n", res[@"audio_dir"] ?: @""];
    if (res[@"video_path"] && res[@"video_size_bytes"]) {
        [info appendFormat:@"Video: %@ (%.2f MB%@)\n", res[@"video_path"], [res[@"video_size_bytes"] doubleValue] / 1048576.0,
            res[@"video_preset"] ? [NSString stringWithFormat:@", %@", res[@"video_preset"]] : @""];
    }
    if (res[@"video_error"]) [info appendFormat:@"Video error: %@\n", res[@"video_error"]];
    NSArray *tracks = res[@"tracks"];
    if ([tracks isKindOfClass:[NSArray class]]) {
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *t in tracks) if (t[@"name"]) [names addObject:t[@"name"]];
        if (names.count) [info appendFormat:@"Tracks: %lu - %@\n", (unsigned long)tracks.count, [names componentsJoinedByString:@", "]];
    }
    if (res[@"clip_count"]) [info appendFormat:@"Clips: %@, handles: %@ frames%@\n", res[@"clip_count"], res[@"handles_frames"] ?: @"?",
        res[@"handles_seconds"] ? [NSString stringWithFormat:@" (%.3f s)", [res[@"handles_seconds"] doubleValue]] : @""];
    if (res[@"skipped_silent"] && [res[@"skipped_silent"] integerValue] > 0)
        [info appendFormat:@"Skipped silent clips: %@\n", res[@"skipped_silent"]];
    NSArray *warnings = res[@"warnings"];
    if ([warnings isKindOfClass:[NSArray class]] && warnings.count) {
        NSUInteger n = MIN(warnings.count, 8);
        [info appendFormat:@"\nWarnings (%lu):\n", (unsigned long)warnings.count];
        for (NSUInteger i = 0; i < n; i++) [info appendFormat:@"• %@\n", warnings[i]];
        if (warnings.count > n) [info appendString:@"• …\n"];
    }
    alert.informativeText = info;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

static void EAShowBatchResultAlert(NSDictionary *res, NSString *outputDir) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ EAShowBatchResultAlert(res, outputDir); }); return; }
    NSAlert *alert = [[NSAlert alloc] init];
    if (res[@"error"]) {
        alert.alertStyle = NSAlertStyleWarning;
        alert.messageText = @"Export AAF failed";
        alert.informativeText = [NSString stringWithFormat:@"%@", res[@"error"]];
        [alert addButtonWithTitle:@"OK"];
        [alert runModal];
        return;
    }
    NSInteger failed = [res[@"failed"] integerValue];
    NSInteger exported = [res[@"exported"] integerValue];
    alert.messageText = failed > 0 ? @"AAF batch finished with errors" : @"AAF batch ready";
    NSMutableString *info = [NSMutableString string];
    [info appendFormat:@"Folder: %@\n", res[@"output_dir"] ?: outputDir ?: @""];
    [info appendFormat:@"Projects: %ld of %ld exported%@\n", (long)exported, (long)[res[@"total"] integerValue], failed > 0 ? [NSString stringWithFormat:@", %ld failed", (long)failed] : @""];
    NSArray *files = [res[@"files"] isKindOfClass:[NSArray class]] ? res[@"files"] : @[];
    if (files.count) {
        [info appendString:@"\nFiles:\n"];
        NSUInteger shown = 0;
        for (NSDictionary *f in files) {
            if (shown >= 20) { [info appendString:@"• …\n"]; break; }
            NSString *line = [NSString stringWithFormat:@"• %@", f[@"file"] ?: f[@"name"] ?: @""];
            if (f[@"aaf_size_bytes"]) line = [line stringByAppendingFormat:@" (%.2f MB)", [f[@"aaf_size_bytes"] doubleValue] / 1048576.0];
            if (f[@"clip_count"]) line = [line stringByAppendingFormat:@", clips: %@", f[@"clip_count"]];
            if (f[@"track_count"]) line = [line stringByAppendingFormat:@", tracks: %@", f[@"track_count"]];
            if ([f[@"warning_count"] integerValue] > 0) line = [line stringByAppendingFormat:@", warnings: %@", f[@"warning_count"]];
            [info appendFormat:@"%@\n", line];
            shown++;
        }
    }
    NSArray *errors = [res[@"errors"] isKindOfClass:[NSArray class]] ? res[@"errors"] : @[];
    if (errors.count) {
        [info appendString:@"\nFailed:\n"];
        NSUInteger shown = 0;
        for (NSDictionary *e in errors) {
            if (shown >= 10) { [info appendString:@"• …\n"]; break; }
            [info appendFormat:@"• %@: %@\n", e[@"name"] ?: @"", e[@"error"] ?: @""];
            shown++;
        }
    }
    alert.informativeText = info;
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

static BOOL EAShowSettingsAlert(NSString *message, NSInteger *outHandles, BOOL *outSkipSilent, BOOL *outEmbedAudio) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Export AAF";
    alert.informativeText = message ?: @"";
    NSView *acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 440, 100)];
    NSTextField *lbl = [NSTextField labelWithString:@"Handles, frames:"];
    lbl.frame = NSMakeRect(0, 74, 140, 20);
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(146, 71, 80, 24)];
    field.stringValue = @"15";
    NSButton *chkSilent = [NSButton checkboxWithTitle:@"Skip silent clips (below -80 dBFS)" target:nil action:nil];
    chkSilent.frame = NSMakeRect(0, 46, 440, 20);
    chkSilent.state = NSControlStateValueOn;
    NSButton *chkEmbed = [NSButton checkboxWithTitle:@"Embed audio in AAF (single file)" target:nil action:nil];
    chkEmbed.frame = NSMakeRect(0, 22, 440, 20);
    chkEmbed.state = NSControlStateValueOn;
    NSTextField *lbl2 = [NSTextField labelWithString:@"0-250; clamped to source file edges. Unchecked embed: AAF links WAVs from a sibling folder."];
    lbl2.frame = NSMakeRect(0, 0, 440, 18);
    lbl2.font = [NSFont systemFontOfSize:11];
    lbl2.textColor = [NSColor secondaryLabelColor];
    [acc addSubview:lbl]; [acc addSubview:field]; [acc addSubview:chkSilent]; [acc addSubview:chkEmbed]; [acc addSubview:lbl2];
    alert.accessoryView = acc;
    [alert addButtonWithTitle:@"Export"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert layout];
    if ([alert runModal] != NSAlertFirstButtonReturn) return NO;
    NSInteger frames = field.stringValue.integerValue;
    if (frames < 0) frames = 0;
    if (frames > 250) frames = 250;
    if (outHandles) *outHandles = frames;
    if (outSkipSilent) *outSkipSilent = (chkSilent.state == NSControlStateValueOn);
    if (outEmbedAudio) *outEmbedAudio = (chkEmbed.state == NSControlStateValueOn);
    return YES;
}

@implementation EAExportController
+ (instancetype)shared {
    static EAExportController *c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = [[EAExportController alloc] init]; });
    return c;
}
- (void)menuAction:(id)sender {
    @try { [self runInteractive]; } @catch (NSException *e) {
        EALog(@"menuAction exception: %@", e);
        EAShowResultAlert(@{@"error": [NSString stringWithFormat:@"Error: %@", e.reason ?: @"exception"]}, nil);
    }
}
- (void)runInteractive {
    @try {
        NSArray *selectedProjects = EABrowserSelectedProjects();
        id (*getTL)(void) = (id (*)(void))dlsym(RTLD_DEFAULT, "SpliceKit_getActiveTimelineModule");
        id tl = getTL ? getTL() : nil;
        id seq = tl ? EAMsg(tl, "sequence") : nil;
        if (!seq) {
            EAShowResultAlert(@{@"error": @"No open timeline in Final Cut Pro."}, nil);
            return;
        }
        NSString *activeSeqName = EAStrTrunc(EAMsg(seq, "displayName"), 200) ?: @"";
        // A single browser selection is the normal "active timeline" export,
        // not a batch: if it is not the currently open timeline, open that
        // project first, then show the full dialog with In-Out/video options.
        if (selectedProjects.count == 1) {
            NSDictionary *onlyProj = selectedProjects.firstObject;
            NSString *selName = [onlyProj isKindOfClass:[NSDictionary class]] ? onlyProj[@"name"] : EAStrTrunc(EAMsg(onlyProj, "displayName"), 200);
            id selSeq = [onlyProj isKindOfClass:[NSDictionary class]] ? onlyProj[@"sequence"] : onlyProj;
            if ([selName isKindOfClass:[NSString class]] && selName.length && ![selName isEqualToString:activeSeqName]) {
                id app = [NSApplication sharedApplication];
                id ec = EAMsg(EAMsg(app, "delegate"), "activeEditorContainer");
                SEL loadSel = NSSelectorFromString(@"loadEditorForSequence:");
                if (selSeq && ec && [ec respondsToSelector:loadSel]) {
                    @try {
                        EALog(@"opening selected project '%@' for active-timeline export", selName);
                        ((void (*)(id, SEL, id))objc_msgSend)(ec, loadSel, selSeq);
                        for (int i = 0; i < 40; i++) {
                            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
                            tl = getTL ? getTL() : nil;
                            seq = tl ? EAMsg(tl, "sequence") : nil;
                            if (!seq) continue;
                            activeSeqName = EAStrTrunc(EAMsg(seq, "displayName"), 200) ?: @"";
                            if (seq == selSeq || [activeSeqName isEqualToString:selName]) break;
                        }
                    } @catch (id e) {
                        EALog(@"open selected project exception: %@", EAStrTrunc(e, 200) ?: @"");
                    }
                }
            }
            if ([selName isKindOfClass:[NSString class]] && [selName isEqualToString:activeSeqName] && seq) {
                selectedProjects = @[];
            }
        }
        if (selectedProjects.count > 0) {
            [self runBatchInteractive:selectedProjects];
            return;
        }
        NSString *seqName = activeSeqName.length ? activeSeqName : @"Timeline";
        // Replace only characters that are not allowed in a file name; keep letters,
        // digits, spaces and underscores as-is (default save name = original sequence name).
        NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:*?\"<>|"];
        seqName = [[seqName componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"] ?: @"Timeline";
        seqName = [seqName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!seqName.length) seqName = @"Timeline";

        NSSavePanel *sp = [NSSavePanel savePanel];
        sp.title = @"Export AAF - Choose File";
        sp.prompt = @"Continue";
        sp.nameFieldStringValue = [seqName stringByAppendingString:@".aaf"];
        sp.canCreateDirectories = YES;
        if ([sp runModal] != NSModalResponseOK || !sp.URL) return;
        NSString *aafPath = EAMimeExtensionForPath(sp.URL.path);

        double rangeIn = 0, rangeOut = 0;
        BOOL hasRange = EAReadInOutRangeSeconds(&rangeIn, &rangeOut);
        NSArray<NSString *> *videoPresets = EAVideoPresetNames();
        if (!videoPresets.count) videoPresets = @[@"MP4 Mail"];

        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"Export AAF";
        alert.informativeText = [NSString stringWithFormat:@"Timeline: %@\nFormat: WAV 48 kHz / 24-bit, mono/stereo as in source.\nTracks by role (Dialogue, VO, Effects ...); overlaps go onto additional tracks. Clean clips only, no effects; handles are cut from the source media.", seqName];
        NSView *acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 440, 232)];
        NSTextField *lbl = [NSTextField labelWithString:@"Handles, frames:"];
        lbl.frame = NSMakeRect(0, 204, 140, 20);
        NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(146, 201, 80, 24)];
        field.stringValue = @"15";
        NSButton *chkSilent = [NSButton checkboxWithTitle:@"Skip silent clips (below -80 dBFS)" target:nil action:nil];
        chkSilent.frame = NSMakeRect(0, 176, 440, 20);
        chkSilent.state = NSControlStateValueOn;
        NSButton *chkEmbed = [NSButton checkboxWithTitle:@"Embed audio in AAF (single file)" target:nil action:nil];
        chkEmbed.frame = NSMakeRect(0, 152, 440, 20);
        chkEmbed.state = NSControlStateValueOn;
        NSString *rangeTitle = hasRange
            ? [NSString stringWithFormat:@"Use In-Out range (%.2f - %.2f s, %.2f s)", rangeIn, rangeOut, rangeOut - rangeIn]
            : @"Use In-Out range (no In-Out range marked)";
        NSButton *chkRange = [NSButton checkboxWithTitle:rangeTitle target:nil action:nil];
        chkRange.frame = NSMakeRect(0, 128, 440, 20);
        chkRange.state = hasRange ? NSControlStateValueOn : NSControlStateValueOff;
        chkRange.enabled = hasRange;
        NSButton *chkVideo = [NSButton checkboxWithTitle:@"Render video alongside AAF" target:nil action:nil];
        chkVideo.frame = NSMakeRect(0, 104, 440, 20);
        chkVideo.state = NSControlStateValueOn;
        NSTextField *lblPreset = [NSTextField labelWithString:@"Video preset:"];
        lblPreset.frame = NSMakeRect(0, 77, 100, 20);
        NSPopUpButton *popPreset = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(104, 72, 320, 28) pullsDown:NO];
        [popPreset addItemsWithTitles:videoPresets];
        NSInteger presetIdx = [videoPresets indexOfObject:@"MP4 Mail"];
        if (presetIdx != NSNotFound) [popPreset selectItemAtIndex:presetIdx];
        else if (videoPresets.count) [popPreset selectItemAtIndex:0];
        NSTextField *lbl2 = [NSTextField labelWithString:@"Handles 0-250; clamped to source file edges. Video is saved next to the AAF with the same name. Unchecked embed: AAF links WAVs from a sibling folder."];
        lbl2.frame = NSMakeRect(0, 28, 440, 36);
        lbl2.maximumNumberOfLines = 2;
        lbl2.lineBreakMode = NSLineBreakByWordWrapping;
        lbl2.font = [NSFont systemFontOfSize:11];
        lbl2.textColor = [NSColor secondaryLabelColor];
        [acc addSubview:lbl]; [acc addSubview:field]; [acc addSubview:chkSilent]; [acc addSubview:chkEmbed];
        [acc addSubview:chkRange]; [acc addSubview:chkVideo]; [acc addSubview:lblPreset]; [acc addSubview:popPreset]; [acc addSubview:lbl2];
        alert.accessoryView = acc;
        [alert addButtonWithTitle:@"Export"];
        [alert addButtonWithTitle:@"Cancel"];
        [alert layout];
        if ([alert runModal] != NSAlertFirstButtonReturn) return;
        NSInteger frames = field.stringValue.integerValue;
        if (frames < 0) frames = 0;
        if (frames > 250) frames = 250;
        BOOL skipSilent = (chkSilent.state == NSControlStateValueOn);
        BOOL embedAudio = (chkEmbed.state == NSControlStateValueOn);
        BOOL useInOut = (chkRange.enabled && chkRange.state == NSControlStateValueOn);
        BOOL renderVideo = (chkVideo.state == NSControlStateValueOn);
        NSString *videoPreset = popPreset.titleOfSelectedItem ?: @"MP4 Mail";
        [self startExportToPath:aafPath handles:frames skipSilent:skipSilent embedAudio:embedAudio useInOut:useInOut renderVideo:renderVideo videoPreset:videoPreset];
    } @catch (NSException *e) {
        EALog(@"runInteractive exception: %@", e);
        EAShowResultAlert(@{@"error": [NSString stringWithFormat:@"Dialog error: %@", e.reason ?: @"exception"]}, nil);
    }
}
- (void)runBatchInteractive:(NSArray *)projects {
    @try {
        NSOpenPanel *op = [NSOpenPanel openPanel];
        op.title = @"Export AAF - Choose Output Folder";
        op.prompt = @"Choose Folder";
        op.canChooseDirectories = YES;
        op.canChooseFiles = NO;
        op.canCreateDirectories = YES;
        op.allowsMultipleSelection = NO;
        if ([op runModal] != NSModalResponseOK || !op.URL) return;
        NSString *outDir = op.URL.path;
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *proj in projects) {
            NSString *n = [proj isKindOfClass:[NSDictionary class]] ? (proj[@"name"] ?: @"Timeline") : (EAStrTrunc(EAMsg(proj, "displayName"), 200) ?: @"Timeline");
            if (n.length) [names addObject:n];
        }
        NSMutableString *msg = [NSMutableString stringWithFormat:@"Projects: %lu selected (batch export)\nFolder: %@\n", (unsigned long)projects.count, outDir];
        if (names.count) {
            [msg appendString:@"\n"];
            NSUInteger shown = 0;
            for (NSString *n in names) {
                if (shown >= 8) { [msg appendString:@"• …\n"]; break; }
                [msg appendFormat:@"• %@\n", n];
                shown++;
            }
        }
        [msg appendString:@"\nFormat: WAV 48 kHz / 24-bit, mono/stereo as in source. Each project gets one AAF in the chosen folder; non-project selection is ignored."];
        NSInteger handles = 15; BOOL skipSilent = YES; BOOL embedAudio = YES;
        if (!EAShowSettingsAlert(msg, &handles, &skipSilent, &embedAudio)) return;
        [self startBatchToDir:outDir projects:projects handles:handles skipSilent:skipSilent embedAudio:embedAudio];
    } @catch (NSException *e) {
        EALog(@"runBatchInteractive exception: %@", e);
        EAShowResultAlert(@{@"error": [NSString stringWithFormat:@"Dialog error: %@", e.reason ?: @"exception"]}, nil);
    }
}

- (void)startBatchToDir:(NSString *)outputDir projects:(NSArray *)projects handles:(NSInteger)frames skipSilent:(BOOL)skipSilent embedAudio:(BOOL)embedAudio {
    EAShowProgress([NSString stringWithFormat:@"Preparing %lu project(s)...", (unsigned long)projects.count]);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = EABatchExportBlocking(projects, outputDir, frames, skipSilent, embedAudio, ^(NSString *text) {
            EAShowProgress(text);
        });
        EAHideProgress();
        EAShowBatchResultAlert(res, outputDir);
    });
}

- (void)startExportToPath:(NSString *)aafPath handles:(NSInteger)frames skipSilent:(BOOL)skipSilent embedAudio:(BOOL)embedAudio useInOut:(BOOL)useInOut renderVideo:(BOOL)renderVideo videoPreset:(NSString *)videoPreset {
    EAShowProgress(@"Rendering WAV from source media and building AAF...");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = EAExportBlockingFull(aafPath, frames, skipSilent, embedAudio, useInOut, renderVideo, videoPreset, ^(NSString *text) {
            EAShowProgress(text);
        });
        EAHideProgress();
        EAShowResultAlert(res, aafPath);
    });
}
@end

static BOOL gMenuInstalled = NO;
static void EAInstallMenu(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ EAInstallMenu(); }); return; }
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
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ EAInstallMenu(); });
            } else {
                EALog(@"menu install gave up: Splices menu not found");
            }
            return;
        }
        NSMenu *menu = splicesItem.submenu;
        for (NSMenuItem *it in menu.itemArray) {
            if ([it.title isEqualToString:@"Export AAF…"]) { gMenuInstalled = YES; return; }
        }
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Export AAF…" action:@selector(menuAction:) keyEquivalent:@""];
        item.target = [EAExportController shared];
        [menu addItem:item];
        gMenuInstalled = YES;
        EALog(@"menu item installed in Splices");
    } @catch (id e) {
        EALog(@"menu install exception: %@", EAStrTrunc(e, 200) ?: @"");
    }
}

static void EABootstrap(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        EARegisterRPC();
        dispatch_async(dispatch_get_main_queue(), ^{ EAInstallMenu(); });
    });
}

__attribute__((visibility("default"))) void SpliceKitPlugin_init(void *api) {
    (void)api;
    EABootstrap();
}
__attribute__((constructor)) static void eap_ctor(void) {
    EABootstrap();
}
