#import "YLPModel.h"

@implementation YLPWord
@end

@implementation YLPLine
- (BOOL)hasWordTiming {
    if (self.words.count < 2) return NO;
    // require at least two distinct, increasing start times
    return self.words.lastObject.startTime > self.words.firstObject.startTime;
}
@end

@implementation YLPResult
- (BOOL)hasWordByWord {
    for (YLPLine *l in self.lines) if (l.hasWordTiming) return YES;
    return NO;
}
@end

@implementation YLPSongInfo
- (NSString *)cacheKey {
    NSString *t = self.title ?: @"";
    NSString *a = self.artist ?: @"";
    // Bucket duration to 2s so tiny metadata jitter doesn't fragment the cache
    // (mirrors the userscript's durationBucket de-dup intent).
    long bucket = self.duration > 0 ? (long)llround(self.duration / 2.0) : 0;
    return [NSString stringWithFormat:@"%@|%@|%ld", t.lowercaseString, a.lowercaseString, bucket];
}
@end
