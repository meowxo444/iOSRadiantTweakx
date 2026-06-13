// YLPSubtitleBridge.swift
//
// The single piece that MUST be Swift: TIDAL's lyric line model
//   struct LyricsSubtitle { duration: Double /* seconds */; text: String }
// is a Swift value type that is NOT exposed to the Objective-C runtime, so a
// real `[LyricsSubtitle]` can only be built from Swift.
//
// `YLPSubtitle` is declared with the identical stored-property layout
// (8-byte Double, then 16-byte Swift String). Under Swift 5's stable ABI
// (iOS 15+, which this binary targets) `[YLPSubtitle]` is bit-compatible with
// `[LyricsSubtitle]`: the native collection-view code reads `arr[i].duration`
// and `arr[i].text` and gets exactly our values.
//
// We export plain C entry points via `@_cdecl` (instead of @objc class methods,
// which the Linux Swift toolchain doesn't always surface in the generated
// -Swift.h). `Tweak.xm` calls these as C functions — declared in YLPBridge.h.

import Foundation
import ObjectiveC
import UIKit

// Layout-identical mirror of TIDAL's LyricsSubtitle.
struct YLPSubtitle {
    var duration: Double   // line start time, in SECONDS (native field is literally named `duration`)
    var text: String
}

// ---- ivar offsets, resolved once from the runtime (fallbacks = verified 7555) ----
private var offSubtitleArray: Int  = 0x130
private var offLyricsMode: Int     = 0x122
private var offIsRTL: Int          = 0x121
private var offCollectionView: Int = 0xd8
private var offsetsResolved = false

private func ivarOffset(_ cls: AnyClass, _ name: String, _ fallback: Int) -> Int {
    if let iv = class_getInstanceVariable(cls, name) {
        return ivar_getOffset(iv)
    }
    return fallback
}

private func resolveOffsets() {
    if offsetsResolved { return }
    offsetsResolved = true
    guard let cls = NSClassFromString("_TtC4WiMP11LyricsScene") else { return }
    offSubtitleArray  = ivarOffset(cls, "lyricsSubtitleArray", 0x130)
    offLyricsMode     = ivarOffset(cls, "lyricsMode",          0x122)
    offIsRTL          = ivarOffset(cls, "isRightToLeft",       0x121)
    offCollectionView = ivarOffset(cls, "collectionView",      0xd8)
}

private func basePointer(_ scene: AnyObject) -> UnsafeMutableRawPointer {
    return Unmanaged.passUnretained(scene).toOpaque()
}

/// Build a real `[LyricsSubtitle]` from parallel C arrays and write it into the
/// scene's ivars, then reloadData. Returns the number of lines written.
///
/// - Parameters:
///   - scenePtr: an opaque pointer to a `_TtC4WiMP11LyricsScene` instance
///   - times:    pointer to `count` Doubles (seconds)
///   - texts:    pointer to `count` C strings (UTF-8)
///   - count:    number of lines
///   - timeSynced: 1 -> lyricsMode .timeSynced(0); 0 -> .manual(1)
///   - rtl:      1 -> isRightToLeft
@_cdecl("ylp_apply_lyrics")
public func ylp_apply_lyrics(_ scenePtr: UnsafeMutableRawPointer,
                             _ times: UnsafePointer<Double>,
                             _ texts: UnsafePointer<UnsafePointer<CChar>?>,
                             _ count: Int32,
                             _ timeSynced: Int32,
                             _ rtl: Int32) -> Int32 {
    resolveOffsets()
    let n = Int(count)
    guard n > 0 else { return 0 }

    // 1) Build the bit-compatible array.
    var arr = [YLPSubtitle]()
    arr.reserveCapacity(n)
    for i in 0..<n {
        let t = (texts[i] != nil) ? String(cString: texts[i]!) : ""
        arr.append(YLPSubtitle(duration: times[i], text: t))
    }

    let b = scenePtr

    // 2) Assign into the ivar slot with correct ARC ownership.
    let raw = b.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    if word == 0 {
        slot.initialize(to: arr)              // uninitialized ivar: retain new only
    } else {
        slot.pointee = arr                    // valid old array: release-old + retain-new
    }

    // 3) lyricsMode: 0 = timeSynced, 1 = manual  (1-byte enum)
    b.advanced(by: offLyricsMode).storeBytes(of: (timeSynced != 0) ? 0 : 1, as: UInt8.self)
    // 4) isRightToLeft (1-byte bool)
    b.advanced(by: offIsRTL).storeBytes(of: (rtl != 0) ? 1 : 0, as: UInt8.self)

    // 5) reloadData on the collection view if it exists.
    let cvWord = b.advanced(by: offCollectionView).load(as: UInt.self)
    if cvWord != 0, let cvPtr = UnsafeRawPointer(bitPattern: cvWord) {
        let cv = Unmanaged<AnyObject>.fromOpaque(cvPtr).takeUnretainedValue()
        if let collectionView = cv as? UICollectionView {
            if Thread.isMainThread {
                collectionView.reloadData()
            } else {
                DispatchQueue.main.async { collectionView.reloadData() }
            }
        }
    }
    return Int32(n)
}

/// Best-effort count of the scene's current lyricsSubtitleArray ivar, so the ObjC
/// side can avoid overwriting real native lyrics.
@_cdecl("ylp_native_line_count")
public func ylp_native_line_count(_ scenePtr: UnsafeMutableRawPointer) -> Int32 {
    resolveOffsets()
    let raw = scenePtr.advanced(by: offSubtitleArray)
    let word = raw.load(as: UInt.self)
    if word == 0 { return 0 }
    let slot = raw.bindMemory(to: [YLPSubtitle].self, capacity: 1)
    return Int32(slot.pointee.count)
}
