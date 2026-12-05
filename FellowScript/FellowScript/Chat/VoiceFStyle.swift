// VoiceFStyle.swift -- task 20261204-voice-design-f. Design F "Stillness":
// the one gold alias for every voice control, sizes, and the pure rules
// (waveform validation and fallback, peak binning, ring and scrub geometry,
// level smoothing, swipe threshold). No views here, so all of it is unit-tested.

import SwiftUI
import Foundation

extension Color {
    /// Every design F control uses this one alias, as a flat fill (no gradient,
    /// shadow, glow or halo). It points at the app's own gold token. If Jacey
    /// wants the brand-kit gold, this is the single line to change.
    static let voiceGold = Theme.gold
}

/// Sizes from design-f-delta.md.
nonisolated enum VoiceFSize {
    static let stopButton: CGFloat = 80
    static let stopGlyph: CGFloat = 18
    static let reviewPlay: CGFloat = 72
    static let reviewRing: CGFloat = 220
    static let reviewInnerRadius: CGFloat = 64
    static let reviewBarWidth: CGFloat = 3
    static let reviewBarMin: CGFloat = 6
    static let reviewBarMax: CGFloat = 28
    static let scrubInner: CGFloat = 44
    static let scrubOuter: CGFloat = 110
    static let orb: CGFloat = 76
    static let orbPlay: CGFloat = 36
    static let orbInnerRadius: CGFloat = 26
    static let orbBarWidth: CGFloat = 2
    static let orbBarMin: CGFloat = 4
    static let orbBarMax: CGFloat = 12
    static let orbMaxScale: CGFloat = 1.3
    static let buttonHeight: CGFloat = 48
    static let swipeDistance: CGFloat = 120
    /// Predicted extra travel that stands in for 800 pt/s (a normal-rate
    /// deceleration carries about half a second of velocity).
    static let swipeProjected: CGFloat = 400
    static let seekStep: Double = 5
}

nonisolated enum FSVoiceWave {
    static let barCount = 48
    static let floorValue = 8

    // MARK: Waveform data

    /// The wire waveform when it is exactly 48 ints in 0...255, else nil
    /// (old messages, bad data: the caller draws the fallback ring).
    static func valid(_ values: [Int]?) -> [Int]? {
        guard let values, values.count == barCount, values.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return values
    }

    /// Deterministic decorative ring: same seed, same bars, range 60...200.
    static func fallback(seed: String) -> [Int] {
        var state: UInt64 = 0xcbf29ce484222325
        for byte in seed.utf8 { state = (state ^ UInt64(byte)) &* 0x100000001b3 }
        if state == 0 { state = 0x9E3779B97F4A7C15 }
        func next() -> Double {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return Double(state % 10_000) / 10_000
        }
        let raw = (0..<barCount).map { _ in next() }
        // Smooth over a circular three-tap window so neighbours look related.
        let smooth = (0..<barCount).map { i -> Double in
            (raw[(i + barCount - 1) % barCount] + raw[i] * 2 + raw[(i + 1) % barCount]) / 4
        }
        let lo = smooth.min() ?? 0, hi = smooth.max() ?? 1
        let span = max(hi - lo, 0.0001)
        return smooth.map { 60 + Int((($0 - lo) / span * 140).rounded()) }
    }

    /// Splits metering samples (0...1) into 48 equal windows, takes each
    /// window's maximum, scales so the loudest is 255, floors at 8. nil for no
    /// samples or a silent take (the send then omits the field).
    static func bins(from samples: [Double]) -> [Int]? {
        let n = samples.count
        guard n > 0 else { return nil }
        let maxes: [Double] = (0..<barCount).map { i in
            let start = min(n - 1, i * n / barCount)
            let end = min(n, max(start + 1, (i + 1) * n / barCount))
            return samples[start..<end].max() ?? 0
        }
        guard let loudest = maxes.max(), loudest > 0.001 else { return nil }
        return maxes.map { max(floorValue, min(255, Int(ceil($0 / loudest * 255)))) }
    }

    /// Bar length for a value 0...255 between `minLength` and `maxLength`.
    static func barLength(_ value: Int, minLength: CGFloat, maxLength: CGFloat) -> CGFloat {
        let v = CGFloat(max(0, min(255, value))) / 255
        return minLength + v * (maxLength - minLength)
    }

    /// Bars lit for a progress 0...1: none at rest, otherwise every bar up to
    /// and including the one under the clock hand.
    static func playedBars(progress: Double) -> Int {
        guard progress.isFinite, progress > 0 else { return 0 }
        return min(barCount, Int((min(progress, 1) * Double(barCount)).rounded(.up)))
    }

    // MARK: Ring geometry

    /// Fraction 0...1 clockwise from 12 o'clock for a point around `center`.
    static func fraction(for point: CGPoint, center: CGPoint) -> Double {
        let dx = Double(point.x - center.x), dy = Double(point.y - center.y)
        var angle = atan2(dx, -dy)          // 0 at 12 o'clock, clockwise positive
        if angle < 0 { angle += 2 * .pi }
        return min(1, max(0, angle / (2 * .pi)))
    }

    static func distance(from point: CGPoint, to center: CGPoint) -> Double {
        let dx = Double(point.x - center.x), dy = Double(point.y - center.y)
        return (dx * dx + dy * dy).squareRoot()
    }

    static func inScrubZone(distance: Double) -> Bool {
        distance >= Double(VoiceFSize.scrubInner) && distance <= Double(VoiceFSize.scrubOuter)
    }

    static func progress(position: Double, total: Double?) -> Double {
        guard let total, total > 0, position.isFinite else { return 0 }
        return max(0, min(1, position / total))
    }

    /// Seek target for an adjustable step, clamped to the take.
    static func stepped(position: Double, by delta: Double, total: Double) -> Double {
        max(0, min(total, position + delta))
    }

    // MARK: Recorder level and gestures

    /// AVAudioRecorder power (dB) to 0...1 over -50...0 dB.
    static func level(fromPower db: Float) -> Double {
        guard db.isFinite else { return 0 }
        return max(0, min(1, Double((db + 50) / 50)))
    }

    /// Scale applied to ring `index` (0 inner) for a smoothed level.
    static func ringScale(index: Int, level: Double) -> Double {
        let k = [0.10, 0.07, 0.04]
        return 1 + max(0, min(1, level)) * k[max(0, min(2, index))]
    }

    static func ringOpacityBoost(level: Double) -> Double { 0.1 * max(0, min(1, level)) }

    static func shouldDiscardSwipe(translation: CGFloat, predictedEnd: CGFloat) -> Bool {
        translation >= VoiceFSize.swipeDistance
            || (translation > 40 && predictedEnd - translation >= VoiceFSize.swipeProjected)
    }

    static func timerText(elapsed: Double) -> String { FSVoice.clock(elapsed) }

    /// Seconds left shown once the last 30 seconds begin; nil before.
    static func secondsLeft(elapsed: Double) -> Int? {
        let remaining = Double(FSVoice.maxDurationMs) / 1000 - elapsed
        guard remaining <= Double(FSVoice.warningMs) / 1000 else { return nil }
        return max(0, Int(remaining.rounded(.up)))
    }
}

/// One-pole smoother: attack 60 ms (rising), release 250 ms (falling).
nonisolated struct VoiceLevelSmoother {
    private(set) var value: Double = 0
    static let attack = 0.06
    static let release = 0.25

    mutating func next(_ target: Double, dt: Double) -> Double {
        let tau = target > value ? Self.attack : Self.release
        let a = 1 - exp(-max(dt, 0) / tau)
        value += (target - value) * a
        return value
    }

    mutating func reset() { value = 0 }
}
