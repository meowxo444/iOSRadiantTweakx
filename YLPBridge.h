// YLPBridge.h — C declarations for the Swift @_cdecl bridge (YLPSubtitleBridge.swift).
#ifndef YLP_BRIDGE_H
#define YLP_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Build a real Swift [LyricsSubtitle] from parallel arrays and write it into the
// scene (an _TtC4WiMP11LyricsScene*). Returns lines written.
int32_t ylp_apply_lyrics(void *scene,
                         const double *times,
                         const char *const *texts,
                         int32_t count,
                         int32_t timeSynced,
                         int32_t rtl);

// Current native lyricsSubtitleArray count for the scene (0 if empty).
int32_t ylp_native_line_count(void *scene);

// Word-by-word layer (YLPKaraoke.swift). `jsonUTF8` is an array of
//   { "line": <itemIndex>, "ls": <lineStartSec>,
//     "words": [ { "s":start, "e":end, "n":utf16len, "bg":0|1 }, ... ] }
// covering only lines that have word timing. Starts a CADisplayLink that repaints
// the active line's native label each frame. Call ylp_karaoke_stop on teardown.
void ylp_karaoke_start(void *scene, const char *jsonUTF8);
void ylp_karaoke_stop(void *scene);

#ifdef __cplusplus
}
#endif

#endif /* YLP_BRIDGE_H */
