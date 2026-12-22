//
//  MorphingSymbolView.swift
//  Glidify
//
//  Shared AppKit-backed SF Symbol view that renders native macOS 26 vector effects
//  (drawOn stroke-curl for shuffle, clockwise rotate + magic replace for repeat, and
//  magic replace for play/pause) consistently across SwiftUI and AppKit players.
//

import AppKit
import QuartzCore
import SwiftUI

enum PlaybackSymbolEffect {
    case none
    case drawOnCurl
    case rotateClockwise
}

final class PassThroughSymbolImageView: NSImageView {
    override func hitTest(_: NSPoint) -> NSView? { nil }
}

struct MorphingSymbolView: NSViewRepresentable {
    let symbolName: String
    let pointSize: CGFloat
    var weight: NSFont.Weight = .semibold
    var tint: NSColor = .white
    var effect: PlaybackSymbolEffect = .none
    var triggerToken: Int = 0
    var opticalOffsetX: CGFloat = 0

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> PassThroughSymbolImageView {
        let iv = PassThroughSymbolImageView()
        iv.imageScaling = .scaleNone
        iv.isEditable = false
        iv.wantsLayer = true
        iv.layer?.masksToBounds = false
        return iv
    }

    func updateNSView(_ iv: PassThroughSymbolImageView, context: Context) {
        let coord = context.coordinator
        let cfgKey = "\(Int((pointSize * 2).rounded()))-\(weight.rawValue)"
        let nameChanged = (coord.lastSymbolName != nil && coord.lastSymbolName != symbolName)
        let cfgChanged = (coord.lastSymbolName != nil && coord.lastConfigKey != cfgKey)
        if coord.lastConfigKey != cfgKey {
            coord.lastConfigKey = cfgKey
            if cfgChanged && !nameChanged && iv.window != nil {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.20
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                iv.layer?.add(fade, forKey: "morphWeightFade")
            }
            iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        }

        let rgb = tint.usingColorSpace(.sRGB) ?? tint
        let tintHex = String(
            format: "%02x%02x%02x%02x",
            Int((rgb.redComponent * 255).rounded()),
            Int((rgb.greenComponent * 255).rounded()),
            Int((rgb.blueComponent * 255).rounded()),
            Int((rgb.alphaComponent * 255).rounded()),
        )
        let tintChanged = (coord.lastSymbolName != nil && coord.lastTintHex != tintHex)

        if tintChanged || coord.lastSymbolName == nil {
            coord.lastTintHex = tintHex
            if tintChanged && !nameChanged && iv.window != nil {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.24
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                iv.layer?.add(fade, forKey: "morphTintFade")
            }
            iv.contentTintColor = tint
        }

        if coord.lastSymbolName != symbolName,
           let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        {
            if nameChanged && iv.window != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if #available(macOS 26.0, *) {
                    iv.setSymbolImage(img, contentTransition: .replace.magic(fallback: .downUp.byLayer), options: .nonRepeating)
                } else {
                    iv.image = img
                }
            } else {
                iv.image = img
            }
            coord.lastSymbolName = symbolName
        }

        if let prevToken = coord.lastTriggerToken, prevToken != triggerToken, iv.window != nil,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        {
            if #available(macOS 26.0, *) {
                switch effect {
                case .drawOnCurl:
                    iv.addSymbolEffect(.drawOn.individually, options: .nonRepeating.speed(1.25))
                case .rotateClockwise:
                    iv.addSymbolEffect(.rotate.clockwise.byLayer, options: .nonRepeating.speed(1.3))
                case .none:
                    break
                }
            }
        }
        coord.lastTriggerToken = triggerToken

        let bounds = iv.bounds
        let cx = bounds.midX
        let cy = bounds.midY
        var target = CATransform3DIdentity
        if abs(opticalOffsetX) > 0.01 {
            target = CATransform3DTranslate(target, cx + opticalOffsetX, cy, 0)
            target = CATransform3DTranslate(target, -cx, -cy, 0)
        }
        if coord.lastOffsetX != nil && abs((coord.lastOffsetX ?? 0) - opticalOffsetX) > 0.01 && iv.window != nil {
            let from = iv.layer?.presentation()?.transform ?? iv.layer?.transform ?? target
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            iv.layer?.transform = target
            CATransaction.commit()
            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = from
            spring.toValue = target
            spring.mass = 1
            spring.stiffness = 620
            spring.damping = 38
            spring.duration = spring.settlingDuration
            iv.layer?.add(spring, forKey: "morphOffset")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            iv.layer?.transform = target
            CATransaction.commit()
        }
        coord.lastOffsetX = opticalOffsetX
    }

    final class Coordinator {
        var lastSymbolName: String?
        var lastTintHex = ""
        var lastConfigKey = ""
        var lastTriggerToken: Int?
        var lastOffsetX: CGFloat?
    }
}
