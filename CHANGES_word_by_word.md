# Word-by-word ("karaoke") for TIDAL iOS — what changed

This extends `iOSRadiantLyricsTweak` (v10) with **word-by-word highlighting**, v11.

## The honest constraint (read this first)

TIDAL's native iOS lyrics model is **strictly line-level**: `LyricsSubtitle { duration: Double; text: String }` — one timestamp + one string per line, rendered by `LyricsCollectionViewCell`'s single `label`, with native sync advancing a whole-**line** index (`focusedPosition` +0x128). There is **no native field for intra-line word timing**. That's exactly why v10 (and the userscript blueprint) dropped word-by-word.

So word-by-word **cannot** be expressed in the native data model. The only faithful way to add it *without throwing away the native layout* is to **layer a per-frame repaint on top of the native cells**: let the native line system run unchanged (it still decides which line is active and scrolls/centres it), and only **recolour the active line's existing `UILabel`** each frame so the sung portion is bright and the rest dim — a left-to-right fill. That is what this adds.

What stays 100% native: the data source, the cells, the layout/sizing, scrolling, line focus, haptics, blur, RTL, and the line-level timing. What's new: a `CADisplayLink` that paints the active line's label.

## Files changed

| File | Change |
|---|---|
| **`YLPKaraoke.swift`** (new) | The karaoke engine. Watches `focusedPosition` (+0x128), finds the active line's live cell + `label` (+0x8), and repaints it each frame with a word/char fill. Clock = native line-start anchored + gated by `MPNowPlayingInfoCenter` playback rate (freezes on pause, follows seeks). Torn down on scene disappear / track change. |
| `YLPModel.h/.m` | New `YLPWord { startTime, endTime, text, isBackground }`; `YLPLine.words` + `hasWordTiming`; `YLPResult.hasWordByWord`. |
| `YLPFetcher.m` | Now **preserves** the per-word `syllabus[]` that KPoe and Radiant already return (it was being discarded). `YLPAttachWords` normalizes each line so `concat(words) == line.text` exactly, so the engine can map highlight ranges by walking word lengths — no fuzzy matching. LRCLIB stays line-only. |
| `YLPBridge.h` | Declares `ylp_karaoke_start(scene, jsonUTF8)` / `ylp_karaoke_stop(scene)`. |
| `Tweak.xm` | After the native line array is injected, builds the per-line word JSON and calls `ylp_karaoke_start`; stops the engine on `viewDidDisappear:` and for tracks without word timing. |
| `Makefile` | Adds `YLPKaraoke.swift`. |
| `control` | v11.0.0; description updated; `Architecture` corrected to `iphoneos-arm64`. |

## How the fill is driven

1. Native sync sets `focusedPosition` to the active line (unchanged — we rely on it).
2. The display link reads that index, re-anchors a clock to that line's start time, and gates it by the MP playback rate.
3. For the active line's words: words fully in the past → bright; future → dim; the current word fills **character-by-character** by `(t − wordStart)/wordDuration`.
4. On line change it restores the previous label (`attributedText = nil` → native styling resumes) and moves on.

Native font, alignment, line-break and kerning are copied into the attributed string so switching to `attributedText` doesn't reflow the line.

## Word-timing sources

- **Radiant / Atomix** (`type: "Word"`) and **KPoe / LyricsPlus** (`syllabus[]`) — both already returned per-syllable `{ text, time(ms), duration(ms), isBackground }`; we now keep it.
- **LRCLIB** — line-level only; those tracks keep the native line highlight automatically (engine simply isn't started for them).

## Known limitations / notes

- **Only for externally-sourced lyrics.** Injection (and therefore karaoke) runs only when the native array is empty (`ylp_native_line_count == 0`), so we never overwrite TIDAL's own lyrics. Adding word fill on top of TIDAL's *own* line lyrics would mean overriding native content — out of scope by design.
- **Offsets are build-7555-specific** (`focusedPosition` 0x128, cell `label` 0x8, `collectionView` 0xd8). They're resolved by ivar name where possible with these as fallbacks; a TIDAL update may require re-verification. Add a `CFBundleVersion` guard before shipping widely.
- **Clock accuracy** is bounded by re-anchoring on every line change, so word fill can't drift more than one line's worth; MP rate handles pause/seek. If TIDAL exposes a precise playback-position accessor, anchoring to it would tighten sub-line accuracy further.
- Build on a macOS/Theos toolchain (`make package`); it can't be cross-compiled in a Linux analysis sandbox (no iOS SDK).
