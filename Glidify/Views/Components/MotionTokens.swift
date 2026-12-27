//
//  MotionTokens.swift
//  Glidify
//
//  Shared SwiftUI and AppKit/CoreAnimation motion presets so hover, press,
//  pill transitions, panels, and fades feel consistent across the entire app.
//
//  Intentionally NOT governed here:
//  - Heart favorite bounce (`CALayer.glidifyAddFavoriteBounce` / `.symbolEffect(.bounce)`)
//  - Queue / playlist drag-and-drop reorder physics
//  - Ambient backdrop drifts (`SpicyMeshBackdrop`, `InspectorShimmerBackdrop`)
//  - Skeleton shimmer pulse (`0.95s`)
//

import QuartzCore
import SwiftUI

enum MotionTokens {
    struct SpringSpec: Sendable {
        let response: Double
        let dampingFraction: Double

        var swiftUI: Animation {
            .spring(response: response, dampingFraction: dampingFraction)
        }

        /// Exact undamped natural stiffness for `mass = 1` matching SwiftUI `.spring(response:dampingFraction:)`.
        var stiffness: CGFloat {
            let omega = (2.0 * Double.pi) / response
            return CGFloat(omega * omega)
        }

        /// Exact damping coefficient for `mass = 1` matching SwiftUI `.spring(response:dampingFraction:)`.
        var damping: CGFloat {
            let omega = (2.0 * Double.pi) / response
            return CGFloat(2.0 * dampingFraction * omega)
        }

        func caSpring(keyPath: String, initialVelocity: CGFloat = 0) -> CASpringAnimation {
            let anim = CASpringAnimation(keyPath: keyPath)
            anim.mass = 1.0
            anim.stiffness = stiffness
            anim.damping = damping
            anim.initialVelocity = initialVelocity
            anim.duration = anim.settlingDuration
            return anim
        }

        func swiftUIDelayed(_ delay: Double) -> Animation {
            swiftUI.delay(delay)
        }
    }

    // MARK: - Core Spring Presets (5 shared curves)

    /// Hover highlights on rows, cards, buttons, and sidebar/popover items.
    static let hoverSpec = SpringSpec(response: 0.22, dampingFraction: 0.78)
    /// Tactile button / chip / toggle press feedback.
    static let pressSpec = SpringSpec(response: 0.18, dampingFraction: 0.74)
    /// Sliding pills, segmented tabs, sort pickers, and compact mode switches.
    static let pillSpec = SpringSpec(response: 0.28, dampingFraction: 0.84)
    /// Panels, sheets, overlays, drawers, and expanding sections.
    static let panelSpec = SpringSpec(response: 0.34, dampingFraction: 0.86)
    /// Smooth glide highlight option for sidebar navigation (`smoothGlide` mode).
    static let glideSpec = SpringSpec(response: 0.28, dampingFraction: 0.84)

    static let hover: Animation = hoverSpec.swiftUI
    static let press: Animation = pressSpec.swiftUI
    static let pill: Animation = pillSpec.swiftUI
    static let panel: Animation = panelSpec.swiftUI
    static let glide: Animation = glideSpec.swiftUI

    // MARK: - Fade & Slide Durations

    static let fadeFastDuration: Double = 0.16
    static let fadeDuration: Double = 0.22
    static let fadeSlowDuration: Double = 0.34
    /// Shared across synced lyrics auto-scroll, manual sync return, and floating lyrics.
    static let lyricsSlideDuration: Double = 0.42

    static let fadeFast: Animation = .easeOut(duration: fadeFastDuration)
    static let fade: Animation = .easeInOut(duration: fadeDuration)
    static let fadeSlow: Animation = .easeInOut(duration: fadeSlowDuration)
    static let lyricsSlide: Animation = .easeInOut(duration: lyricsSlideDuration)

    // MARK: - CoreAnimation Timing Functions

    static let timingEaseOut = CAMediaTimingFunction(name: .easeOut)
    static let timingEaseInOut = CAMediaTimingFunction(name: .easeInEaseOut)

    static func caSpring(_ spec: SpringSpec, keyPath: String, initialVelocity: CGFloat = 0) -> CASpringAnimation {
        spec.caSpring(keyPath: keyPath, initialVelocity: initialVelocity)
    }
}
