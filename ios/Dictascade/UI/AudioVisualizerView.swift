import SwiftUI

// Same as the macOS overlay's visualizer (macos/Dictascade/UI/RecordingOverlay.swift).
/// Scrolling level bars. Bars sit on a fixed audio-time grid and move at constant
/// speed along a virtual track, so timing does not depend on how audio buffers
/// arrive; each bar shows the mean level of its interval. The track is mapped onto
/// the pill so the middle has constant spacing and speed, while in the edge zones
/// (`edgeZone` of the width on each side) spacing and speed grow toward the edge
/// (bars slow down after entering and speed up before leaving) and bars are
/// enlarged. Drawing runs slightly behind the audio.
struct AudioVisualizerView: View {
    let meter: AudioLevelMeter
    /// Height that a full-scale bar fills; the canvas may be taller so that
    /// enlarged edge bars can extend beyond it. Nil: the canvas height (the
    /// loudest edge bars are then clipped, which is rare).
    var bandHeight: CGFloat? = nil
    private let barWidth: CGFloat = 2.5
    private let barPitch: CGFloat = 4.5      // bar width + gap in the middle zone
    private let speed: CGFloat = 80          // points per second in the middle zone
    private let edgeZone: CGFloat = 0.3      // fraction of the width on each side where bars slow down/speed up and are enlarged
    private let edgeStretch: CGFloat = 3     // spacing/speed multiplier at the very edge
    private let maxEdgeScale: CGFloat = 3  // bar height multiplier at the very edge
    private let scaleCurve: CGFloat = 4      // higher = enlargement concentrated closer to the edge
    private let minBarHeight: CGFloat = 2.5
    private let latency: Double = 0.025      // seconds behind the newest audio (buffers arrive every ~11 ms)

    var body: some View {
        TimelineView(.animation) { context in
            Canvas { ctx, size in
                guard let head = meter.audioTime(at: context.date, latency: latency) else { return }
                let bandHeight = bandHeight ?? size.height
                let track = Track(width: size.width, edgeZone: edgeZone, edgeStretch: edgeStretch)
                let interval = Double(barPitch / speed)
                let fadeZone: CGFloat = 0.15 // fraction of width for edge fade
                var index = floor(head / interval)

                while true {
                    let time = index * interval
                    // Distance travelled along the track since entering at the right edge.
                    let travelled = CGFloat(head - time) * speed
                    if travelled > track.length { break }
                    index -= 1
                    guard time > 0, travelled >= 0 else { continue }
                    // Audio not delivered yet (e.g. a Bluetooth stall) is drawn as silence
                    // and fills in when the backlog arrives, so bars never jump.
                    let rms = meter.level(from: time - interval, to: time) ?? 0
                    let x = size.width - track.screenDistance(travelled)

                    let level = CGFloat(normalizeLevel(rms))
                    let barHeight = max(minBarHeight, level * bandHeight)

                    let position = x / size.width
                    // Fade only at the exit (left) edge: new bars enter at the right
                    // edge at full opacity so what is said now shows up immediately.
                    let fade = position < fadeZone ? max(0, position / fadeZone) : 1

                    // Enlargement at both edges, growing exponentially toward the edge.
                    let closeness = max(0, 1 - min(position, 1 - position) / edgeZone) // 1 at the edge
                    let growth = (exp(scaleCurve * closeness) - 1) / (exp(scaleCurve) - 1)
                    let scaledHeight = barHeight * (1 + (maxEdgeScale - 1) * growth)
                    let rect = CGRect(
                        x: x - barWidth,
                        y: (size.height - scaledHeight) / 2,
                        width: barWidth,
                        height: scaledHeight
                    )
                    let opacity = (0.3 + Double(level) * 0.7) * Double(fade)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2), with: .color(.primary.opacity(opacity)))
                }
            }
        }
    }

    /// Maps distance along the virtual track (constant speed) to distance from the
    /// right edge on screen. Linear in the middle; in each edge zone the slope rises
    /// linearly from 1 at the zone boundary to `edgeStretch` at the edge, so speed
    /// and spacing change smoothly.
    private struct Track {
        let middle: CGFloat     // screen width (= track length) of the middle zone
        let zone: CGFloat       // screen width of one edge zone
        let zoneLength: CGFloat // track length of one edge zone
        let stretch: CGFloat

        init(width: CGFloat, edgeZone: CGFloat, edgeStretch: CGFloat) {
            zone = width * edgeZone
            middle = width - 2 * zone
            stretch = edgeStretch
            // Screen width of a zone = ∫ slope = L + (stretch - 1) * L / 2.
            zoneLength = zone / (1 + (edgeStretch - 1) / 2)
        }

        var length: CGFloat { middle + 2 * zoneLength }

        /// Screen distance covered after `v` track points into a zone, from its inner boundary.
        private func zoneDistance(_ v: CGFloat) -> CGFloat {
            v + (stretch - 1) * v * v / (2 * zoneLength)
        }

        func screenDistance(_ travelled: CGFloat) -> CGFloat {
            if travelled <= zoneLength {
                return zone - zoneDistance(zoneLength - travelled)
            }
            if travelled <= zoneLength + middle {
                return zone + (travelled - zoneLength)
            }
            return zone + middle + zoneDistance(min(travelled - zoneLength - middle, zoneLength))
        }
    }

    private func normalizeLevel(_ level: Float) -> Float {
        guard level > 0 else { return 0 }
        let dbFloor: Float = -50
        let dbCeil: Float = -10
        let db = 20 * log10(level)
        let normalized = (db - dbFloor) / (dbCeil - dbFloor)
        return max(0, min(1, normalized))
    }
}
