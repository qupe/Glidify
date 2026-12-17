//
//  UIScaleState.swift
//  Spotifly
//
//  User-configurable interface scale (85%..145%) persisted across launches.
//

import SwiftUI

@MainActor
@Observable
final class UIScaleState {
    static let shared = UIScaleState()

    static let storageKey = "uiScaleFactor"
    static let minScale: CGFloat = 0.85
    static let maxScale: CGFloat = 1.45
    static let presets: [CGFloat] = [0.90, 1.00, 1.15, 1.25, 1.40]

    var scale: CGFloat {
        didSet {
            let clamped = Self.clamp(scale)
            if abs(clamped - scale) > 0.0001 {
                scale = clamped
                return
            }
            UserDefaults.standard.set(Double(clamped), forKey: Self.storageKey)
        }
    }

    var percentage: Int {
        Int((scale * 100).rounded())
    }

    var dynamicTypeSize: DynamicTypeSize {
        switch scale {
        case ..<0.92: .small
        case ..<1.08: .medium
        case ..<1.20: .large
        case ..<1.32: .xLarge
        case ..<1.42: .xxLarge
        default: .xxxLarge
        }
    }

    static func clamp(_ value: CGFloat) -> CGFloat {
        let stepped = (value * 20).rounded() / 20
        return min(maxScale, max(minScale, stepped))
    }

    private init() {
        if UserDefaults.standard.object(forKey: Self.storageKey) != nil {
            let saved = UserDefaults.standard.double(forKey: Self.storageKey)
            scale = Self.clamp(CGFloat(saved))
        } else {
            scale = 1.0
        }
    }
}
