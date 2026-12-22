//
//  PlayPauseMorphIcon.swift
//  Glidify
//
//  Topology-matched, 100% interruptible vector Play <-> Pause morphing icon using the classic
//  Google Material / YouTube Mobile pattern: the Play triangle splits along its horizontal
//  axis of symmetry into two mirrored halves that square into bars while rotating 90° around
//  the center. Avoids vertical-split "bent roof" artifacts and SF Symbols `.replace.magic`
//  rapid-toggle snaps by driving vertices and rotation from one scalar `progress`.
//

import SwiftUI

struct PlayPauseMorphIcon: View {
    let isPlaying: Bool
    let size: CGFloat
    var color: Color = .white

    var body: some View {
        let progress: Double = isPlaying ? 1.0 : 0.0
        let strokeW = max(1.0, size * 0.12)
        // Combine fill + rounded stroke inside an opaque alpha mask first so translucent
        // colors (e.g. macOS dark .labelColor at ~0.85 or disabled 0.35) never double-blend.
        Rectangle()
            .fill(color)
            .mask {
                ZStack {
                    PlayPauseMorphShape(progress: progress)
                        .fill(.white)
                    PlayPauseMorphShape(progress: progress)
                        .stroke(
                            .white,
                            style: StrokeStyle(lineWidth: strokeW, lineCap: .round, lineJoin: .round),
                        )
                }
            }
            .frame(width: size, height: size)
            // Critically damped spring stays velocity-continuous on rapid double-taps
            // while removing snap/overshoot for a soft, unhurried morph.
            .animation(.spring(response: 0.44, dampingFraction: 1.0), value: isPlaying)
    }
}

private struct PlayPauseMorphShape: Shape {
    var progress: Double // 0.0 = play, 1.0 = pause

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let t = max(0.0, min(1.0, progress))

        @inline(__always)
        func lerp(_ a: Double, _ b: Double) -> CGFloat {
            CGFloat(a + (b - a) * t)
        }

        // At t=0: two mirrored halves share y = 0.50 to form an optically centered Play triangle
        // (outer bounds x: 0.20..0.84, y: 0.12..0.88 with strokeW = 0.12).
        // At t=1: two horizontal bars (x: 0.18..0.82, y: 0.24..0.35 & 0.65..0.76) rotated +90° CW
        // into crisp vertical Pause bars (outer bounds x: 0.18..0.41 & 0.59..0.82, y: 0.12..0.88).
        var path = Path()

        // Top half of Play -> Top horizontal bar (-> Right vertical bar after +90° CW)
        path.move(to: CGPoint(x: lerp(0.26, 0.18) * w, y: lerp(0.18, 0.24) * h))
        path.addLine(to: CGPoint(x: lerp(0.78, 0.82) * w, y: lerp(0.50, 0.24) * h))
        path.addLine(to: CGPoint(x: lerp(0.78, 0.82) * w, y: lerp(0.50, 0.35) * h))
        path.addLine(to: CGPoint(x: lerp(0.26, 0.18) * w, y: lerp(0.50, 0.35) * h))
        path.closeSubpath()

        // Bottom half of Play -> Bottom horizontal bar (-> Left vertical bar after +90° CW)
        path.move(to: CGPoint(x: lerp(0.26, 0.18) * w, y: lerp(0.50, 0.65) * h))
        path.addLine(to: CGPoint(x: lerp(0.78, 0.82) * w, y: lerp(0.50, 0.65) * h))
        path.addLine(to: CGPoint(x: lerp(0.78, 0.82) * w, y: lerp(0.50, 0.76) * h))
        path.addLine(to: CGPoint(x: lerp(0.26, 0.18) * w, y: lerp(0.82, 0.76) * h))
        path.closeSubpath()

        // Bake rotation directly into the path so vertices and angle stay locked to the exact
        // same `t` on every frame (including mid-flight rapid double-tap reversals).
        let angle = CGFloat(Double.pi * 0.5 * t)
        let cx = rect.midX
        let cy = rect.midY
        let transform = CGAffineTransform(translationX: cx, y: cy)
            .rotated(by: angle)
            .translatedBy(x: -cx, y: -cy)

        return path.applying(transform)
    }
}
