// YLPController.h — track detection, cache, and orchestration.
//
// Replaces the userscript's TidalIntegration. Detects the current track via
// real signals (PlayerScene track-change hook + MPNowPlayingInfoCenter poll),
// applies the userscript's metadata-cleaning guards, runs the fetch waterfall
// off the main thread with abort-on-change, caches results, and exposes the
// current track's lines to the LyricsScene hook for injection.

#import <Foundation/Foundation.h>
#import "YLPModel.h"

NS_ASSUME_NONNULL_BEGIN

extern NSString *const kYLPLyricsReadyNotification;   // posted (main thread) when lines for current track resolve/clear

@interface YLPController : NSObject
+ (instancetype)shared;

/// Start MPNowPlayingInfoCenter polling.
- (void)start;

/// Feed a candidate track object (from a PlayerScene/PlayQueue hook). Extracts
/// metadata best-effort; if unusable it falls back to MPNowPlayingInfoCenter.
- (void)observeTrackObject:(nullable id)trackObject;

/// Re-evaluate the current track from MPNowPlayingInfoCenter (poll/notification).
- (void)refreshFromNowPlaying;

/// Lines for the currently playing track, or nil if none fetched yet.
- (nullable YLPResult *)currentLines;

/// Whether we currently have external lines for the playing track.
- (BOOL)hasLinesForCurrentTrack;
@end

NS_ASSUME_NONNULL_END
