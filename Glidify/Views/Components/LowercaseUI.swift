//
//  LowercaseUI.swift
//  Glidify
//
//  Optional experimental lowercase UI mode (#228), off by default.
//  SwiftUI subtrees inherit `.textCase(.lowercase)` from window/popover roots;
//  AppKit views use `LowercaseUI.setText`/`setAttributedTitle` plus a safe
//  live `NSView` pass on toggle so switching works immediately with zero swizzling.
//

import AppKit
import ObjectiveC
import SwiftUI

extension Notification.Name {
    static let glidifyLowercaseUIChanged = Notification.Name("com.qupe.Glidify.lowercaseUIChanged")
}

@MainActor
@Observable
final class LowercaseUIState {
    static let shared = LowercaseUIState()
    static let storageKey = "lowercaseUIEnabled"

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.storageKey)
            NotificationCenter.default.post(name: .glidifyLowercaseUIChanged, object: isEnabled)
            LowercaseUI.applyToAllWindows()
        }
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.storageKey)
    }
}

@MainActor
enum LowercaseUI {
    private static var rawStringKey: UInt8 = 0
    private static var rawAttributedKey: UInt8 = 0
    private static var rawTitleKey: UInt8 = 0
    private static var rawTooltipKey: UInt8 = 0

    static var isEnabled: Bool {
        LowercaseUIState.shared.isEnabled
    }

    static func text(_ raw: String) -> String {
        isEnabled ? raw.localizedLowercase : raw
    }

    static func attributed(_ raw: NSAttributedString) -> NSAttributedString {
        guard isEnabled, raw.length > 0 else { return raw }
        let mutable = NSMutableAttributedString(attributedString: raw)
        let full = NSRange(location: 0, length: mutable.length)
        mutable.beginEditing()
        mutable.enumerateAttributes(in: full, options: []) { attrs, range, _ in
            let piece = (raw.string as NSString).substring(with: range).localizedLowercase
            mutable.replaceCharacters(in: range, with: NSAttributedString(string: piece, attributes: attrs))
        }
        mutable.endEditing()
        return mutable
    }

    static func setText(_ label: NSTextField, _ raw: String) {
        objc_setAssociatedObject(label, &rawStringKey, raw as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        objc_setAssociatedObject(label, &rawAttributedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        label.stringValue = text(raw)
    }

    static func setTitle(_ button: NSButton, _ raw: String) {
        objc_setAssociatedObject(button, &rawTitleKey, raw as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        objc_setAssociatedObject(button, &rawAttributedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        button.title = text(raw)
    }

    static func setAttributedTitle(_ button: NSButton, _ raw: NSAttributedString) {
        objc_setAssociatedObject(button, &rawAttributedKey, raw, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        objc_setAssociatedObject(button, &rawTitleKey, nil, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        button.attributedTitle = attributed(raw)
    }

    static func applyToAllWindows() {
        for window in NSApp.windows {
            if let content = window.contentView {
                apply(to: content)
            }
        }
    }

    static func apply(to root: NSView) {
        let lower = isEnabled
        walk(root, lowercase: lower)
    }

    private static func walk(_ view: NSView, lowercase: Bool) {
        // Never alter lyrics layers or text editors.
        let typeName = String(describing: type(of: view))
        if typeName.contains("Karaoke") || view is NSTextView || view is NSSecureTextField {
            return
        }

        if let tip = objc_getAssociatedObject(view, &rawTooltipKey) as? NSString {
            view.toolTip = lowercase ? (tip as String).localizedLowercase : (tip as String)
        } else if let currentTip = view.toolTip, !currentTip.isEmpty, lowercase {
            objc_setAssociatedObject(view, &rawTooltipKey, currentTip as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            view.toolTip = currentTip.localizedLowercase
        }

        if let field = view as? NSTextField {
            if !field.isEditable {
                if let raw = objc_getAssociatedObject(field, &rawStringKey) as? NSString {
                    let rawStr = raw as String
                    let expectedLower = rawStr.localizedLowercase
                    if field.stringValue == rawStr || field.stringValue == expectedLower {
                        field.stringValue = lowercase ? expectedLower : rawStr
                    } else if lowercase {
                        // Label was updated directly outside `setText`; track its new raw text.
                        objc_setAssociatedObject(field, &rawStringKey, field.stringValue as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                        field.stringValue = field.stringValue.localizedLowercase
                    }
                } else if lowercase {
                    let current = field.stringValue
                    if !current.isEmpty {
                        objc_setAssociatedObject(field, &rawStringKey, current as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                        field.stringValue = current.localizedLowercase
                    }
                }
            }
        } else if let button = view as? NSButton {
            if let rawAttr = objc_getAssociatedObject(button, &rawAttributedKey) as? NSAttributedString {
                button.attributedTitle = lowercase ? attributed(rawAttr) : rawAttr
            } else if let rawTitle = objc_getAssociatedObject(button, &rawTitleKey) as? NSString {
                let rawStr = rawTitle as String
                let expectedLower = rawStr.localizedLowercase
                if button.title == rawStr || button.title == expectedLower {
                    button.title = lowercase ? expectedLower : rawStr
                } else if lowercase {
                    objc_setAssociatedObject(button, &rawTitleKey, button.title as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    button.title = button.title.localizedLowercase
                }
            } else if lowercase {
                let current = button.title
                if !current.isEmpty {
                    objc_setAssociatedObject(button, &rawTitleKey, current as NSString, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                    button.title = current.localizedLowercase
                }
            }
        }

        if let table = view as? NSTableView {
            table.reloadData()
        }

        for sub in view.subviews {
            walk(sub, lowercase: lowercase)
        }
    }
}
