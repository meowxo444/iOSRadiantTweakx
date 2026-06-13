// YLPKaraoke.swift
//
// Word-by-word ("karaoke") highlighting layered ON TOP of TIDAL's native
// LyricsScene — without replacing the data source, the cells, the layout, the
// scrolling, the line-focus, or the haptics.
//
// Why this is the only honest way to do word-by-word "in the native layout":
//   The native model is strictly line-level — LyricsSubtitle { duration, text }.
//   There is no native concept of intra-line word timing. So we let the native
//   line system run unchanged (it decides which LINE is active via focusedPosition
//   and scrolls/centres it), and we only repaint the *active line's existing
//   UILabel* each frame so the already-sung portion is bright and the rest dim —
//   a left-to-right fill across the line. When the active line changes, we restore
//   the previous label and move on.
//
// Word timing comes from Radiant ("Word" type) / KPoe (`syllabus[]`), which the
// fetcher now preserves. LRCLIB has none, so those tracks simply keep the native
// line-level highlight (no words -> engine does nothing).
//
// Clock: anchored to native line focus (the source of truth) and gated by the
// MPNowPlayingInfoCenter playback rate so the fill freezes on pause and follows
// seeks. currentTime = lineStart + (host - anchorHost) * rate, re-anchored every
// time focusedPosition changes.

import Foundation
import UIKit
import QuartzCore
import MediaPlayer
import ObjectiveC

// MARK: - word model (decoded from the JSON the ObjC side passes in)

private struct KWord {
    let start: Double      // seconds (absolute, same clock as line start)
    let end:   Double
    let len:   Int         // UTF-16 length of this word's text (for NSRange math)
    let bg:    Bool        // background / ad-lib -> rendered a touch lighter
}

private struct KLine {
    let start: Double
    let words: [KWord]
}

// MARK: - per-scene state

private final class KState {
    weak var scene: AnyObject?
    var lines: [Int: KLine] = [:]          // native item index -> word timing
    var link: CADisplayLink?
    var lastActive: Int = -1
    weak var lastLabel: UILabel?
    var bright: UIColor = .white
    var dim:    UIColor = UIColor(white: 1.0, alpha: 0.30)
    // clock
    var anchorHost: CFTimeInterval = 0
    var anchorTime: Double = 0
    var rate: Double = 1.0
    var lastRateCheck: CFTimeInterval = 0
}

// MARK: - offset resolution (shared fallbacks with the bridge, verified 7555)

private var kOffFocused = 0x128
private var kOffCollV   = 0xd8
private var kOffCellLbl = 0x8
private var kOffResolved = false

private func kResolve() {
    if kOffResolved { return }
    kOffResolved = true
    if let s = NSClassFromString("_TtC4WiMP11LyricsScene") {
        if let iv = class_getInstanceVariable(s, "focusedPosition") { kOffFocused = ivar_getOffset(iv) }
        // collectionView is a lazy var ($__lazy_storage_$_collectionView) -> KVC name fails; keep 0xd8.
    }
    if let c = NSClassFromString("_TtC4WiMP24LyricsCollectionViewCell"),
       let iv = class_getInstanceVariable(c, "label") {
        kOffCellLbl = ivar_getOffset(iv)
    }
}

// MARK: - engine

private final class YLPKaraokeEngine {
    static let shared = YLPKaraokeEngine()
    private var states: [UInt: KState] = [:]

    private func key(_ p: UnsafeMutableRawPointer) -> UInt { UInt(bitPattern: p) }

    func start(_ scenePtr: UnsafeMutableRawPointer, json: String) {
        kResolve()
        guard let data = json.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
            stop(scenePtr); return
        }
        var map: [Int: KLine] = [:]
        for entry in arr {
            guard let idx = entry["line"] as? Int,
                  let rawWords = entry["words"] as? [[String: Any]],
                  rawWords.count >= 2 else { continue }
            let lineStart = (entry["ls"] as? Double) ?? (rawWords.first?["s"] as? Double) ?? 0
            var ws: [KWord] = []
            for w in rawWords {
                let s = (w["s"] as? Double) ?? 0
                let e = (w["e"] as? Double) ?? s
                let len = (w["n"] as? Int) ?? 0
                let bg = ((w["bg"] as? Int) ?? 0) != 0
                ws.append(KWord(start: s, end: max(e, s), len: len, bg: bg))
            }
            map[idx] = KLine(start: lineStart, words: ws)
        }
        if map.isEmpty { stop(scenePtr); return }

        let k = key(scenePtr)
        let st = states[k] ?? KState()
        st.scene = Unmanaged<AnyObject>.fromOpaque(scenePtr).takeUnretainedValue()
        st.lines = map
        st.lastActive = -1
        states[k] = st

        if st.link == nil {
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            if #available(iOS 15.0, *) {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            }
            link.add(to: .main, forMode: .common)
            st.link = link
            objc_setAssociatedObject(link, &linkKeyTag, NSNumber(value: k), .OBJC_ASSOCIATION_RETAIN)
        }
        refreshRate(st)
    }

    func stop(_ scenePtr: UnsafeMutableRawPointer) {
        let k = key(scenePtr)
        guard let st = states[k] else { return }
        restore(st)
        st.link?.invalidate()
        st.link = nil
        states.removeValue(forKey: k)
    }

    private func restore(_ st: KState) {
        st.lastLabel?.attributedText = nil       // fall back to native .text + native colour
        st.lastLabel = nil
        st.lastActive = -1
    }

    // MARK: clock

    private func refreshRate(_ st: KState) {
        let np = MPNowPlayingInfoCenter.default().nowPlayingInfo
        let r = (np?[MPNowPlayingInfoPropertyPlaybackRate] as? Double) ?? 1.0
        st.rate = r
        st.lastRateCheck = CACurrentMediaTime()
    }

    private func currentTime(_ st: KState) -> Double {
        let host = CACurrentMediaTime()
        if host - st.lastRateCheck > 0.5 { refreshRate(st) }
        return st.anchorTime + (host - st.anchorHost) * st.rate
    }

    private func reanchor(_ st: KState, lineStart: Double) {
        // Native focus just moved to this line, so its start time is "now".
        st.anchorTime = lineStart
        st.anchorHost = CACurrentMediaTime()
        refreshRate(st)
    }

    // MARK: per-frame

    @objc private func tick(_ link: CADisplayLink) {
        guard let num = objc_getAssociatedObject(link, &linkKeyTag) as? NSNumber else { return }
        let k = num.uintValue
        guard let st = states[k] else { link.invalidate(); return }
        guard let scene = st.scene else { stopByKey(k); return }   // scene deallocated

        let base = Unmanaged.passUnretained(scene).toOpaque()
        let active = base.advanced(by: kOffFocused).load(as: Int.self)

        if active < 0 {                       // nothing focused -> drop any override
            if st.lastActive != -1 { restore(st) }
            return
        }
        if active != st.lastActive {
            // line changed: restore old label, re-anchor clock to the new line.
            st.lastLabel?.attributedText = nil
            st.lastLabel = nil
            st.lastActive = active
            if let kl = st.lines[active] { reanchor(st, lineStart: kl.start) }
        }

        guard let kl = st.lines[active] else { return }   // no words for this line -> native highlight stands
        let t = currentTime(st)

        // Before the first word actually starts, leave the native bright label alone.
        if t < (kl.words.first?.start ?? 0) - 0.05 {
            st.lastLabel?.attributedText = nil
            return
        }

        guard let label = activeLabel(base: base, item: active) else { return }  // off-screen -> catch up later
        if st.lastLabel !== label {
            // first time we touch this label this activation: sample native bright colour,
            // but only trust it if it's actually opaque (avoid a first-frame dim race).
            if let c = label.textColor {
                var a: CGFloat = 1
                c.getWhite(nil, alpha: &a)
                if a >= 0.6 { st.bright = c; st.dim = c.withAlphaComponent(0.30) }
            }
            st.lastLabel = label
        }
        paint(label: label, line: kl, t: t, st: st)
    }

    private func stopByKey(_ k: UInt) {
        guard let st = states[k] else { return }
        st.link?.invalidate()
        states.removeValue(forKey: k)
    }

    // Find the live native cell for the active line and return its UILabel (ivar +0x8).
    private func activeLabel(base: UnsafeMutableRawPointer, item: Int) -> UILabel? {
        let cvWord = base.advanced(by: kOffCollV).load(as: UInt.self)
        guard cvWord != 0, let cvPtr = UnsafeRawPointer(bitPattern: cvWord) else { return nil }
        let cvObj = Unmanaged<AnyObject>.fromOpaque(cvPtr).takeUnretainedValue()
        guard let cv = cvObj as? UICollectionView else { return nil }
        guard let cell = cv.cellForItem(at: IndexPath(item: item, section: 0)) else { return nil }
        let cb = Unmanaged.passUnretained(cell).toOpaque()
        let lw = cb.advanced(by: kOffCellLbl).load(as: UInt.self)
        guard lw != 0, let lp = UnsafeRawPointer(bitPattern: lw) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(lp).takeUnretainedValue() as? UILabel
    }

    // Build the attributed string with a left-to-right fill across the line.
    private func paint(label: UILabel, line: KLine, t: Double, st: KState) {
        let full = label.attributedText?.string ?? label.text ?? ""
        let ns = full as NSString
        if ns.length == 0 { return }

        let attr = NSMutableAttributedString(string: full)
        let whole = NSRange(location: 0, length: ns.length)
        // Preserve the native look exactly: same font, alignment, line-break and
        // kerning — otherwise switching to attributedText would reflow the line.
        let baseFont = label.font ?? UIFont.boldSystemFont(ofSize: 24)
        attr.addAttribute(.font, value: baseFont, range: whole)
        let para = NSMutableParagraphStyle()
        para.alignment = label.textAlignment
        para.lineBreakMode = label.lineBreakMode
        attr.addAttribute(.paragraphStyle, value: para, range: whole)

        var loc = 0
        for w in line.words {
            let wlen = (w.len > 0) ? w.len : 0
            // clamp range to the label's actual text length (defensive)
            if loc >= ns.length { break }
            let len = min(wlen, ns.length - loc)
            if len <= 0 { continue }
            let range = NSRange(location: loc, length: len)
            loc += len

            let bright = w.bg ? st.bright.withAlphaComponent(0.75) : st.bright
            let dim    = st.dim

            if t >= w.end {
                attr.addAttribute(.foregroundColor, value: bright, range: range)
            } else if t < w.start {
                attr.addAttribute(.foregroundColor, value: dim, range: range)
            } else {
                // active word: fill character-by-character (the karaoke sweep).
                let dur = max(w.end - w.start, 0.0001)
                let f = max(0.0, min(1.0, (t - w.start) / dur))
                let sungChars = Int((Double(len) * f).rounded())
                if sungChars > 0 {
                    attr.addAttribute(.foregroundColor, value: bright,
                                      range: NSRange(location: range.location, length: min(sungChars, len)))
                }
                if sungChars < len {
                    attr.addAttribute(.foregroundColor, value: dim,
                                      range: NSRange(location: range.location + sungChars, length: len - sungChars))
                }
            }
        }
        // any trailing chars beyond the last word (shouldn't happen — concat==text) -> bright
        if loc < ns.length {
            attr.addAttribute(.foregroundColor, value: st.bright, range: NSRange(location: loc, length: ns.length - loc))
        }
        label.attributedText = attr
    }
}

private var linkKeyTag: UInt8 = 0

// MARK: - C entry points called from Tweak.xm

@_cdecl("ylp_karaoke_start")
public func ylp_karaoke_start(_ scene: UnsafeMutableRawPointer, _ jsonUTF8: UnsafePointer<CChar>) {
    let json = String(cString: jsonUTF8)
    if Thread.isMainThread {
        YLPKaraokeEngine.shared.start(scene, json: json)
    } else {
        DispatchQueue.main.async { YLPKaraokeEngine.shared.start(scene, json: json) }
    }
}

@_cdecl("ylp_karaoke_stop")
public func ylp_karaoke_stop(_ scene: UnsafeMutableRawPointer) {
    if Thread.isMainThread {
        YLPKaraokeEngine.shared.stop(scene)
    } else {
        DispatchQueue.main.async { YLPKaraokeEngine.shared.stop(scene) }
    }
}
