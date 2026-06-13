/**
 * YouLy+ for TIDAL iOS — v11.0 (word-by-word)
 *
 * Goal:
 *   • Keep TIDAL's native lyrics layout as-is (native cells, layout, scroll,
 *     line-focus, haptics, blur, RTL are all reused unchanged).
 *   • Line-by-line lyrics from the userscript's provider waterfall, rendered in
 *     the stock LyricsScene; native lyrics button shown when we have content.
 *   • NEW: word-by-word ("karaoke") highlighting. The native model is strictly
 *     line-level (LyricsSubtitle { duration, text }), so word sync CANNOT live in
 *     the native data model. Instead, YLPKaraoke (Swift) layers it on top: it
 *     watches the native active-line index (focusedPosition +0x128) and, via a
 *     CADisplayLink, repaints ONLY the active line's existing UILabel each frame
 *     with a left-to-right fill driven by per-word timing from Radiant/KPoe
 *     (`syllabus[]`). Lines without word timing (e.g. LRCLIB) keep the native
 *     line-level highlight. Nothing else about the layout changes.
 *
 * How it works (all addresses/offsets verified against build 7555):
 *   - YLPController detects the current track (PlayerScene track-change hook +
 *     MPNowPlayingInfoCenter poll), runs the userscript's provider waterfall
 *     (YLPFetcher: KPoe → Radiant → LRCLIB → catalog-normalize) off-main with
 *     abort-on-change, and caches [YLPLine] (now incl. per-line [YLPWord]) by track.
 *   - When LyricsScene appears (viewWillAppear:) or lyricsDidChange: fires with an
 *     empty native array, YLPSubtitleBridge (Swift) materializes a real
 *     [LyricsSubtitle] and writes ivars +0x130 / +0x122 / +0x121, then reloadData.
 *   - If the result carries word timing, the per-line word breakdown is handed to
 *     YLPKaraoke, which runs the display-link fill on the active line. It is torn
 *     down on viewDidDisappear: and when a track has no word timing.
 *   - The native lyrics button (PlayerScene +0x270) is kept visible when we have
 *     lines for the current track; its native didTapLyricsButton: action runs.
 *
 * NOTE on the previous v9 implementation (now replaced):
 *   - It wrote NSDictionary/millisecond data into a Swift [LyricsSubtitle] ivar
 *     (type+unit mismatch → no render / crash). Fixed via the Swift bridge.
 *   - It hooked MediaController.setCurrentItem:/PlayQueueManager.setCurrentTrack:/
 *     Player.play: — none of those selectors exist in this binary, so detection
 *     never fired. Replaced with real triggers.
 *   - Its bundle filter was com.tidal.wimp; the app id is com.aspiro.TIDAL. Fixed.
 *   - It re-tinted lyrics purple and added a custom pill (UI changes). Removed.
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "YLPModel.h"
#import "YLPController.h"
#import "YLPBridge.h"   // C entry points exported from YLPSubtitleBridge.swift (@_cdecl)

// ============================================================================
#pragma mark - Verified ivar offsets (build 7555). Swift side resolves at runtime;
//               we use these only for the lyrics-button (+0x270) on PlayerScene.
// ============================================================================
static const ptrdiff_t kPlayerSceneLyricsButtonOffset = 0x270;

// ============================================================================
#pragma mark - Helpers
// ============================================================================

static BOOL YLPFirstLineRTL(YLPResult *result) {
    for (YLPLine *l in result.lines) {
        if (l.text.length) {
            static NSRegularExpression *re; static dispatch_once_t once;
            dispatch_once(&once, ^{
                re = [NSRegularExpression regularExpressionWithPattern:
                      @"[\\x{0600}-\\x{06FF}\\x{0590}-\\x{05FF}\\x{0750}-\\x{077F}\\x{FB50}-\\x{FDFF}\\x{FE70}-\\x{FEFF}]"
                      options:0 error:nil];
            });
            return [re numberOfMatchesInString:l.text options:0 range:NSMakeRange(0, l.text.length)] > 0;
        }
    }
    return NO;
}

// Inject the controller's current lines into a LyricsScene instance via the Swift bridge.
// Only injects when the scene has no native lines (we never overwrite real TIDAL lyrics).
static BOOL YLPInjectIntoScene(id scene) {
    if (!scene) return NO;
    YLPResult *result = [[YLPController shared] currentLines];
    if (result.lines.count == 0) return NO;

    void *scenePtr = (__bridge void *)scene;

    // Respect native lyrics: if TIDAL already populated the array, do nothing.
    if (ylp_native_line_count(scenePtr) > 0) return NO;

    NSUInteger count = result.lines.count;
    double *times = (double *)malloc(sizeof(double) * count);
    const char **texts = (const char **)malloc(sizeof(char *) * count);
    // Keep NSString backing alive for the duration of the call.
    NSMutableArray<NSString *> *retain = [NSMutableArray arrayWithCapacity:count];
    NSUInteger i = 0;
    for (YLPLine *l in result.lines) {
        times[i] = l.startTime;
        NSString *t = l.text ?: @"";
        [retain addObject:t];
        texts[i] = [t UTF8String];   // valid while `t` is retained by `retain`
        i++;
    }
    BOOL synced = (result.syncType == YLPSyncTypeSynced);
    int32_t n = ylp_apply_lyrics(scenePtr, times, texts, (int32_t)count,
                                 synced ? 1 : 0, YLPFirstLineRTL(result) ? 1 : 0);
    free(times);
    free(texts);
    if (n > 0) NSLog(@"[YouLy+] injected %d lines into LyricsScene (%@)", n, synced ? @"synced" : @"manual");

    // ---- word-by-word layer ----------------------------------------------
    // If any line carries word timing, hand the per-line word breakdown to the
    // Swift karaoke engine, which repaints the active line's native label each
    // frame. Lines without words (e.g. LRCLIB) simply aren't included and keep
    // the native line-level highlight.
    if (n > 0 && synced && result.hasWordByWord) {
        NSMutableArray *payload = [NSMutableArray array];
        NSUInteger idx = 0;
        for (YLPLine *l in result.lines) {
            if (l.hasWordTiming) {
                NSMutableArray *words = [NSMutableArray arrayWithCapacity:l.words.count];
                for (YLPWord *w in l.words) {
                    NSUInteger utf16len = [(w.text ?: @"") length];  // NSString length == UTF-16 units
                    [words addObject:@{ @"s": @(w.startTime),
                                        @"e": @(w.endTime),
                                        @"n": @(utf16len),
                                        @"bg": @(w.isBackground ? 1 : 0) }];
                }
                [payload addObject:@{ @"line": @(idx), @"ls": @(l.startTime), @"words": words }];
            }
            idx++;
        }
        if (payload.count) {
            NSData *jd = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
            if (jd) {
                NSString *js = [[NSString alloc] initWithData:jd encoding:NSUTF8StringEncoding];
                ylp_karaoke_start(scenePtr, [js UTF8String]);
                NSLog(@"[YouLy+] word-by-word: %lu lines karaoke-enabled", (unsigned long)payload.count);
            }
        }
    } else {
        ylp_karaoke_stop(scenePtr);   // no words for this track -> ensure no stale engine
    }
    return n > 0;
}

// Find the PlayerScene's native lyricsButton (ivar +0x270) and keep it visible when we have lines.
static void YLPUpdateLyricsButton(id playerScene) {
    if (!playerScene) return;
    if (![[YLPController shared] hasLinesForCurrentTrack]) return;   // leave native behavior alone otherwise
    @try {
        Ivar iv = class_getInstanceVariable([playerScene class], "lyricsButton");
        UIButton *btn = nil;
        if (iv) {
            btn = object_getIvar(playerScene, iv);
        } else {
            void *raw = (__bridge void *)playerScene;
            btn = (__bridge UIButton *)(*(void **)((uint8_t *)raw + kPlayerSceneLyricsButtonOffset));
        }
        if ([btn isKindOfClass:[UIButton class]]) {
            if (btn.hidden) btn.hidden = NO;
            if (btn.alpha < 0.99) btn.alpha = 1.0;
            btn.enabled = YES;
            btn.userInteractionEnabled = YES;
        }
    } @catch (__unused NSException *e) {}
}

// ============================================================================
#pragma mark - Hook: LyricsScene  (the native renderer — we inject our lines here)
// ============================================================================

%hook _TtC4WiMP11LyricsScene

// Native observer for lyric payload changes. After the app processes its own
// (possibly empty) payload, inject ours if the array ended up empty.
- (void)lyricsDidChange:(id)notification {
    %orig;
    YLPInjectIntoScene(self);
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    // Inject before the collection view is shown so it loads with our data.
    YLPInjectIntoScene(self);
}

// Tear down the per-frame karaoke display link when the lyrics screen goes away,
// so we never touch a torn-down scene/collection view.
- (void)viewDidDisappear:(BOOL)animated {
    ylp_karaoke_stop((__bridge void *)self);
    %orig;
}

%end

// ============================================================================
#pragma mark - Hook: PlayerScene  (track changes + native lyrics button)
// ============================================================================

%hook _TtC4WiMP11PlayerScene

// Real track-change signal (verified to exist on PlayerScene).
- (void)mediaItemWillPlayNotification {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

// Lyrics button tap. We let the native presentation run (it builds the real
// LyricsScene, which our LyricsScene hook then populates). This also guarantees
// that when we forced the button visible for an externally-sourced track, the
// tap opens the stock panel exactly as it would for native lyrics.
- (void)didTapLyricsButton:(id)sender {
    %orig;
    // Re-assert injection a beat after the panel transition begins, in case the
    // scene's lyricsDidChange:/viewWillAppear: ran before our data was ready.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIWindow *win = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *w in ((UIWindowScene *)s).windows) { if (w.isKeyWindow) { win = w; break; } }
            }
            if (win) break;
        }
        Class LyricsSceneCls = objc_getClass("_TtC4WiMP11LyricsScene");
        if (!LyricsSceneCls || !win) return;
        // Iteratively walk the view-controller tree to find a presented
        // LyricsScene and inject (no recursive block -> no retain cycle).
        NSMutableArray<UIViewController *> *stack = [NSMutableArray array];
        if (win.rootViewController) [stack addObject:win.rootViewController];
        while (stack.count) {
            UIViewController *vc = stack.lastObject;
            [stack removeLastObject];
            if ([vc isKindOfClass:LyricsSceneCls]) { YLPInjectIntoScene(vc); }
            for (UIViewController *child in vc.childViewControllers) [stack addObject:child];
            if (vc.presentedViewController) [stack addObject:vc.presentedViewController];
        }
    });
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
    YLPUpdateLyricsButton(self);
    // re-assert shortly after, for late-resolving fetches
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        YLPUpdateLyricsButton(weakSelf);
    });
}

%end

// ============================================================================
#pragma mark - Hook: PlayQueueManager  (real queue-driven track changes)
// ============================================================================
// These selectors DO exist on PlayQueueManager (verified). We use them only as
// extra detection triggers; the actual current-track read goes through
// MPNowPlayingInfoCenter inside the controller.

%hook _TtC4WiMP16PlayQueueManager

- (void)playWithItems:(id)items source:(id)source options:(id)options {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playCurrentItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playNextItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

- (void)playPreviousItemWithInteraction:(id)interaction {
    %orig;
    [[YLPController shared] refreshFromNowPlaying];
}

%end

// ============================================================================
#pragma mark - NowPlaying scenes (host of PlayerScene) — refresh button state
// ============================================================================
// These classes exist; PlayerScene is embedded in them. Hooking their layout
// pass lets us re-assert the native button when our lines resolve late.

%hook _TtC4WiMP22NowPlayingPremiumScene

- (void)viewDidLoad {
    %orig;
    __weak typeof(self) weakSelf = self;
    [[NSNotificationCenter defaultCenter] addObserverForName:kYLPLyricsReadyNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) {
        // PlayerScene is ivar "playerScene" on the premium scene (+0x140).
        @try {
            id strongSelf = weakSelf;
            id ps = [strongSelf valueForKey:@"playerScene"];
            YLPUpdateLyricsButton(ps);
        } @catch (__unused NSException *e) {}
    }];
}

%end

// ============================================================================
#pragma mark - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        NSLog(@"[YouLy+] v10.0 (native-faithful) initializing for %@", [NSBundle mainBundle].bundleIdentifier);
        [[YLPController shared] start];
    }
}
