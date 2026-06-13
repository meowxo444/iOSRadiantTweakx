#import "YLPController.h"
#import "YLPFetcher.h"
#import <MediaPlayer/MediaPlayer.h>

NSString *const kYLPLyricsReadyNotification = @"YLPLyricsReadyNotification";

#pragma mark - metadata cleaning (ports of the userscript guards)

static NSString *YLPCNormalize(NSString *s) {
    NSString *out = [(s ?: @"") lowercaseString];
    NSArray *parts = [out componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSString *p in parts) if (p.length) [kept addObject:p];
    return [kept componentsJoinedByString:@" "];
}

static BOOL YLPIsGenericArtist(NSString *artist) {
    NSString *a = YLPCNormalize(artist);
    static NSSet *generic; static dispatch_once_t once;
    dispatch_once(&once, ^{ generic = [NSSet setWithArray:@[@"tidal", @"tracks", @"music"]]; });
    return a.length == 0 || [generic containsObject:a];
}

static BOOL YLPLooksLikeBadMetadata(NSString *title, NSString *artist) {
    NSString *t = YLPCNormalize(title), *a = YLPCNormalize(artist);
    if (!t.length || !a.length) return YES;
    static NSSet *genericTitles, *genericArtists; static dispatch_once_t once;
    dispatch_once(&once, ^{
        genericTitles = [NSSet setWithArray:@[@"tracks",@"track",@"albums",@"album",@"artists",@"artist",
                                              @"playlists",@"playlist",@"videos",@"video",@"home",@"explore",
                                              @"search",@"collection",@"mixes",@"tidal"]];
        genericArtists = [NSSet setWithArray:@[@"tidal",@"tracks",@"music"]];
    });
    return [genericTitles containsObject:t] && [genericArtists containsObject:a];
}

// repairSongInfo: split "Title / Artist" / "Title - Artist" when artist is generic.
static void YLPRepairInfo(YLPSongInfo *info) {
    if (!info) return;
    if (YLPIsGenericArtist(info.artist) && [info.title rangeOfString:@" / "].location != NSNotFound) {
        NSArray *parts = [info.title componentsSeparatedByString:@" / "];
        if (parts.count >= 2) {
            info.artist = [parts.lastObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            info.title  = [[[parts subarrayWithRange:NSMakeRange(0, parts.count-1)] componentsJoinedByString:@" / "]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        }
    }
    if (YLPIsGenericArtist(info.artist)) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"\\s[-\\x{2013}\\x{2014}]\\s" options:0 error:nil];
        NSTextCheckingResult *m = [re firstMatchInString:info.title options:0 range:NSMakeRange(0, info.title.length)];
        if (m) {
            NSString *sep = [info.title substringWithRange:m.range];
            NSArray *parts = [info.title componentsSeparatedByString:sep];
            if (parts.count >= 2) {
                info.artist = [parts.lastObject stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                info.title  = [[[parts subarrayWithRange:NSMakeRange(0, parts.count-1)] componentsJoinedByString:sep]
                               stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            }
        }
    }
}

#pragma mark -

@implementation YLPController {
    NSString *_currentKey;        // cacheKey of the playing track
    YLPResult *_currentResult;    // resolved lines for _currentKey (may be nil while fetching)
    NSCache<NSString *, YLPResult *> *_cache;
    NSTimer *_poll;

    // 2-confirmation debounce (userscript SONG_CHANGE_CONFIRM_COUNT)
    NSString *_pendingKey;
    NSInteger _pendingCount;
}

+ (instancetype)shared {
    static YLPController *inst; static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [self new]; });
    return inst;
}

- (instancetype)init {
    if ((self = [super init])) {
        _cache = [NSCache new];
        _cache.countLimit = 60;
    }
    return self;
}

- (void)start {
    if (_poll) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_poll = [NSTimer scheduledTimerWithTimeInterval:2.5 target:self
                                                     selector:@selector(refreshFromNowPlaying)
                                                     userInfo:nil repeats:YES];
        // a couple of early kicks after launch
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self refreshFromNowPlaying]; });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [self refreshFromNowPlaying]; });
    });
}

#pragma mark track-object extraction (best effort; Swift models often won't KVC)

- (YLPSongInfo *)infoFromTrackObject:(id)obj {
    if (!obj) return nil;
    NSString *title = nil, *artist = nil, *album = nil, *isrc = nil; double dur = 0;
    @try {
        id t = [obj valueForKey:@"title"] ?: [obj valueForKey:@"name"];
        if ([t isKindOfClass:[NSString class]]) title = t;

        id a = [obj valueForKey:@"artistName"];
        if ([a isKindOfClass:[NSString class]]) artist = a;
        if (!artist) {
            a = [obj valueForKey:@"artist"];
            if ([a isKindOfClass:[NSString class]]) artist = a;
            else if (a) { id an = [a valueForKey:@"name"]; if ([an isKindOfClass:[NSString class]]) artist = an; }
        }
        id al = [obj valueForKey:@"albumTitle"] ?: [obj valueForKey:@"album"];
        if ([al isKindOfClass:[NSString class]]) album = al;
        else if (al) { id an = [al valueForKey:@"title"] ?: [al valueForKey:@"name"]; if ([an isKindOfClass:[NSString class]]) album = an; }

        id d = [obj valueForKey:@"duration"] ?: [obj valueForKey:@"totalDuration"];
        if ([d respondsToSelector:@selector(doubleValue)]) dur = [d doubleValue];

        id i = [obj valueForKey:@"isrc"] ?: [obj valueForKey:@"ISRC"];
        if ([i isKindOfClass:[NSString class]]) isrc = i;
    } @catch (__unused NSException *e) {}

    if (!title.length || !artist.length) return nil;
    YLPSongInfo *info = [YLPSongInfo new];
    info.title = title; info.artist = artist; info.album = album ?: @""; info.duration = dur; info.isrc = isrc;
    return info;
}

- (YLPSongInfo *)infoFromNowPlaying {
    NSDictionary *np = [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo;
    if (!np) return nil;
    NSString *title  = np[MPMediaItemPropertyTitle];
    NSString *artist = np[MPMediaItemPropertyArtist];
    if (!title.length || !artist.length) return nil;
    YLPSongInfo *info = [YLPSongInfo new];
    info.title  = title;
    info.artist = artist;
    info.album  = np[MPMediaItemPropertyAlbumTitle] ?: @"";
    NSNumber *d = np[MPMediaItemPropertyPlaybackDuration];
    info.duration = d ? d.doubleValue : 0;
    info.isrc = nil;   // not available via MPNowPlayingInfoCenter
    return info;
}

#pragma mark entry points

- (void)observeTrackObject:(id)trackObject {
    YLPSongInfo *info = [self infoFromTrackObject:trackObject];
    if (!info) { [self refreshFromNowPlaying]; return; }
    [self considerInfo:info];
}

- (void)refreshFromNowPlaying {
    YLPSongInfo *info = [self infoFromNowPlaying];
    if (info) [self considerInfo:info];
}

- (void)considerInfo:(YLPSongInfo *)info {
    YLPRepairInfo(info);
    if (!info.title.length || !info.artist.length) return;
    if (YLPLooksLikeBadMetadata(info.title, info.artist) || YLPIsGenericArtist(info.artist)) {
        return;   // never query providers with "Tracks"/"TIDAL"
    }

    NSString *key = [info cacheKey];
    if ([key isEqualToString:_currentKey]) return;   // same track, nothing to do

    // 2-confirmation debounce: require the same key twice (or a positive duration) before committing.
    if (![key isEqualToString:_pendingKey]) {
        _pendingKey = key; _pendingCount = 0;
        if (info.duration <= 0) return;   // wait for confirmation unless we already have duration
    }
    _pendingCount++;
    if (info.duration <= 0 && _pendingCount < 2) return;

    _pendingKey = nil; _pendingCount = 0;
    [self commitInfo:info key:key];
}

- (void)commitInfo:(YLPSongInfo *)info key:(NSString *)key {
    _currentKey = key;
    _currentResult = nil;

    YLPResult *cached = [_cache objectForKey:key];
    if (cached) {
        _currentResult = cached;
        [self postReady];
        return;
    }

    NSInteger fid = [[YLPFetcher shared] nextFetchId];   // aborts any previous fetch
    NSLog(@"[YouLy+] track: %@ — %@ (isrc:%@)", info.title, info.artist, info.isrc ?: @"-");
    __weak typeof(self) weakSelf = self;
    [[YLPFetcher shared] fetchForSong:info fetchId:fid completion:^(YLPResult *result) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (![key isEqualToString:self->_currentKey]) return;  // track changed meanwhile
        if (result.lines.count) {
            NSLog(@"[YouLy+] %lu lines from %@", (unsigned long)result.lines.count, result.source);
            [self->_cache setObject:result forKey:key];
            self->_currentResult = result;
        } else {
            NSLog(@"[YouLy+] no lyrics for %@ — %@", info.title, info.artist);
            self->_currentResult = nil;
        }
        [self postReady];
    }];
}

- (void)postReady {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kYLPLyricsReadyNotification object:self];
    });
}

- (YLPResult *)currentLines { return _currentResult; }
- (BOOL)hasLinesForCurrentTrack { return _currentResult.lines.count > 0; }

@end
