// YLPFetcher.h — direct ObjC port of the userscript's LyricsService.
//
// Waterfall (preferredSource == auto), first non-empty wins:
//   1. KPoe / LyricsPlus  (mirrors, /v2/lyrics/get, multi-source)
//   2. Radiant / Atomix   (api.atomix.one auth, rl-api.kineticsand.net no-auth)
//   3. LRCLIB             (exact /api/get, then scored /api/search)
//   4. KPoe catalog normalize (/v1/songlist/search) -> retry KPoe
//
// Each provider also gets a second attempt with the featuring-stripped title.
// One in-flight fetch at a time; a new fetch aborts the previous (fetchId).
// No CORS in a native app, so we use NSURLSession directly (the userscript's
// GM_xmlhttpRequest was only needed to bypass the browser).

#import <Foundation/Foundation.h>
#import "YLPModel.h"

NS_ASSUME_NONNULL_BEGIN

typedef void (^YLPFetchCompletion)(YLPResult *_Nullable result);

@interface YLPFetcher : NSObject
+ (instancetype)shared;

/// Preferred source: @"auto" (default), @"kpoe", @"radiant", or @"lrclib".
/// Read from NSUserDefaults (suite com.aspiro.TIDAL.youlyplus, key "preferredSource").
@property (nonatomic, copy) NSString *preferredSource;

/// Fetch lyrics for `song`. `fetchId` is compared on completion; if a newer
/// fetch started meanwhile the old completion is dropped (abort-on-change).
- (void)fetchForSong:(YLPSongInfo *)song
             fetchId:(NSInteger)fetchId
          completion:(YLPFetchCompletion)completion;

/// Bump to invalidate any in-flight fetch and cancel its tasks.
- (NSInteger)nextFetchId;
- (void)abort;
@end

NS_ASSUME_NONNULL_END
