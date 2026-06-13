// YLPModel.h — line-only lyrics model for the TIDAL iOS port.
//
// The native TIDAL LyricsScene renders from a Swift array of
//   struct LyricsSubtitle { duration: Double /* seconds */; text: String }
// (verified at ivar +0x130 of _TtC4WiMP11LyricsScene, build 7555).
//
// We therefore carry ONLY { startTime(seconds), text } per line — no
// word-by-word syllables, no translation, no romanization. Those userscript
// features cannot be expressed by the native line model and are intentionally
// dropped (per the conversion blueprint).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, YLPSyncType) {
    YLPSyncTypeUnsynced = 0,   // plain text (LRCLIB plainLyrics / KPoe type "None") -> native .manual
    YLPSyncTypeSynced   = 1,   // timestamped lines -> native .timeSynced
};

/// One karaoke word/syllable inside a line. Times are absolute seconds, same
/// clock as YLPLine.startTime. Carried from Radiant ("Word" type) / KPoe
/// (`syllabus[]`). LRCLIB has none -> the line simply has no words and falls
/// back to native line-level highlight.
@interface YLPWord : NSObject
@property (nonatomic, assign) double    startTime;   // seconds
@property (nonatomic, assign) double    endTime;     // seconds (startTime+duration)
@property (nonatomic, copy)   NSString *text;        // the word/syllable substring (may include trailing space)
@property (nonatomic, assign) BOOL      isBackground;// (ad-lib / background vocal) — rendered lighter
@end

/// One displayable lyric line.
@interface YLPLine : NSObject
@property (nonatomic, assign) double    startTime;   // seconds (== native LyricsSubtitle.duration)
@property (nonatomic, copy)   NSString *text;
@property (nonatomic, assign) BOOL      isGap;       // instrumental / ♪ / … — filtered out before display
/// Word-level timing for this line, in order. Empty/nil => no word sync available.
@property (nonatomic, strong, nullable) NSArray<YLPWord *> *words;
/// YES if this line has >= 2 timed words (worth karaoke-highlighting).
@property (nonatomic, readonly) BOOL hasWordTiming;
@end

/// A full result for one track.
@interface YLPResult : NSObject
@property (nonatomic, assign) YLPSyncType syncType;
@property (nonatomic, strong) NSArray<YLPLine *> *lines;   // gap lines already removed
@property (nonatomic, copy)   NSString *source;
/// YES if at least one line carries word-level timing (karaoke is possible).
@property (nonatomic, readonly) BOOL hasWordByWord;
@end

/// Track identity used to query the lyric providers.
@interface YLPSongInfo : NSObject
@property (nonatomic, copy)   NSString *title;
@property (nonatomic, copy)   NSString *artist;
@property (nonatomic, copy)   NSString *album;
@property (nonatomic, assign) double    duration;   // seconds
@property (nonatomic, copy, nullable) NSString *isrc;
/// Stable identity key for caching / de-dup (title|artist|durationBucket).
- (NSString *)cacheKey;
@end

NS_ASSUME_NONNULL_END
