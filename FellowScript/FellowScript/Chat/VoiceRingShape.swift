// VoiceRingShape.swift -- task 20261204-voice-design-f. The 48 radial bars
// shared by the review ring and the orb: bar 0 sits at 12 o'clock and the rest
// follow clockwise, like a clock face. Flat strokes only, no glow.

import SwiftUI
import Foundation

/// The bars in `range`, drawn around the centre of the rect.
struct VoiceRingBars: Shape {
    let values: [Int]
    let innerRadius: CGFloat
    let minLength: CGFloat
    let maxLength: CGFloat
    var range: Range<Int>

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard !values.isEmpty else { return path }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let count = values.count
        for i in range where i >= 0 && i < count {
            let angle = (Double(i) / Double(count)) * 2 * .pi - .pi / 2
            let length = FSVoiceWave.barLength(values[i], minLength: minLength, maxLength: maxLength)
            let c = CGFloat(cos(angle)), s = CGFloat(sin(angle))
            path.move(to: CGPoint(x: center.x + c * innerRadius, y: center.y + s * innerRadius))
            path.addLine(to: CGPoint(x: center.x + c * (innerRadius + length),
                                     y: center.y + s * (innerRadius + length)))
        }
        return path
    }
}

/// Unplayed bars in parchment, played bars in gold, drawn as two flat layers.
struct VoiceRingView: View {
    let values: [Int]
    let progress: Double
    let innerRadius: CGFloat
    let minLength: CGFloat
    let maxLength: CGFloat
    let barWidth: CGFloat
    var unplayedOpacity: Double = 0.40

    var body: some View {
        let played = FSVoiceWave.playedBars(progress: progress)
        let style = StrokeStyle(lineWidth: barWidth, lineCap: .round)
        ZStack {
            VoiceRingBars(values: values, innerRadius: innerRadius, minLength: minLength,
                          maxLength: maxLength, range: 0..<values.count)
                .stroke(Theme.parchment.opacity(unplayedOpacity), style: style)
            VoiceRingBars(values: values, innerRadius: innerRadius, minLength: minLength,
                          maxLength: maxLength, range: 0..<played)
                .stroke(Color.voiceGold, style: style)
        }
    }
}

/// The scrub hit zone: a ring between two radii (centre button excluded).
struct VoiceAnnulus: Shape {
    let inner: CGFloat
    let outer: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        path.addEllipse(in: CGRect(x: c.x - outer, y: c.y - outer, width: outer * 2, height: outer * 2))
        path.addEllipse(in: CGRect(x: c.x - inner, y: c.y - inner, width: inner * 2, height: inner * 2))
        return path
    }
}
