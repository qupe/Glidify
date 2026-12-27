//
//  GlidifyDialogOverlay.swift
//  Glidify
//
//  Native macOS Tahoe-styled alert & form overlay:
//  slightly larger proportions, true transparent NSGlassEffectView card,
//  smooth centered spring enter/exit animation, and Liquid Glass capsule buttons.
//

import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Request & Center

struct GlidifyDialogRequest: Identifiable {
    struct Field {
        let key: String
        let placeholder: String
        let initialValue: String
        let requiresNonEmpty: Bool
    }

    struct CoverEditor {
        let initialURL: URL?
        let hasExistingCover: Bool
        let changeTitle: String
        let removeTitle: String
        let placeholderSymbol: String
    }

    let id = UUID()
    let title: String
    let message: String?
    let fields: [Field]
    let coverEditor: CoverEditor?
    let cancelTitle: String
    let primaryTitle: String
    let isDestructive: Bool
    let onPrimary: (_ values: [String: String], _ pickedCoverURL: URL?, _ removeCover: Bool) -> Void
    let onCancel: (() -> Void)?
}

@MainActor
@Observable
final class GlidifyDialogCenter {
    static let shared = GlidifyDialogCenter()

    var current: GlidifyDialogRequest?
    @ObservationIgnored var isOverlayMounted = false
    @ObservationIgnored private var dismissHandler: ((UUID) -> Void)?

    private init() {}

    func present(_ request: GlidifyDialogRequest) {
        guard isOverlayMounted else {
            presentNativeFallback(request)
            return
        }
        current = request
    }

    func registerDismissHandler(_ handler: ((UUID) -> Void)?) {
        dismissHandler = handler
    }

    func dismissCurrent() {
        guard let req = current else { return }
        if let handler = dismissHandler {
            handler(req.id)
        } else {
            finishDismiss(for: req.id)
        }
    }

    func finishDismiss(for id: UUID) {
        guard current?.id == id else { return }
        dismissHandler = nil
        current = nil
    }

    // Convenience presenters matching existing alert call sites.

    func presentConfirm(
        title: String,
        message: String?,
        actionTitle: String,
        cancelTitle: String = String(localized: "action.cancel"),
        isDestructive: Bool = false,
        onConfirm: @escaping () -> Void,
        onCancel: (() -> Void)? = nil,
    ) {
        present(GlidifyDialogRequest(
            title: title,
            message: message,
            fields: [],
            coverEditor: nil,
            cancelTitle: cancelTitle,
            primaryTitle: actionTitle,
            isDestructive: isDestructive,
            onPrimary: { _, _, _ in onConfirm() },
            onCancel: onCancel,
        ))
    }

    func presentNewPlaylist(
        onCreate: @escaping (String) -> Void,
        onCancel: (() -> Void)? = nil,
    ) {
        present(GlidifyDialogRequest(
            title: String(localized: "playlist.new.title"),
            message: String(localized: "playlist.new.message"),
            fields: [
                .init(
                    key: "name",
                    placeholder: String(localized: "playlist.new.placeholder"),
                    initialValue: "",
                    requiresNonEmpty: true,
                ),
            ],
            coverEditor: nil,
            cancelTitle: String(localized: "action.cancel"),
            primaryTitle: String(localized: "action.create"),
            isDestructive: false,
            onPrimary: { values, _, _ in
                let trimmed = (values["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                onCreate(trimmed)
            },
            onCancel: onCancel,
        ))
    }

    func presentEditPlaylistDetails(
        playlist: Playlist,
        onSave: @escaping (_ name: String, _ description: String, _ pickedCoverURL: URL?, _ removeCover: Bool) -> Void,
        onCancel: (() -> Void)? = nil,
    ) {
        present(GlidifyDialogRequest(
            title: String(localized: "playlist.edit_details.title"),
            message: String(localized: "playlist.edit_details.message"),
            fields: [
                .init(
                    key: "name",
                    placeholder: String(localized: "playlist.edit_details.name"),
                    initialValue: playlist.name,
                    requiresNonEmpty: true,
                ),
                .init(
                    key: "description",
                    placeholder: String(localized: "playlist.edit_details.description"),
                    initialValue: playlist.description ?? "",
                    requiresNonEmpty: false,
                ),
            ],
            coverEditor: .init(
                initialURL: playlist.images.mediumURL ?? playlist.images.variants.first?.url,
                hasExistingCover: !playlist.images.isEmpty,
                changeTitle: String(localized: "playlist.edit_details.change_cover"),
                removeTitle: String(localized: "playlist.remove_cover.action"),
                placeholderSymbol: "music.note.list",
            ),
            cancelTitle: String(localized: "action.cancel"),
            primaryTitle: String(localized: "playlist.edit_details.save"),
            isDestructive: false,
            onPrimary: { values, pickedURL, removeCover in
                let name = (values["name"] ?? "").trimmingCharacters(in: .whitespaces)
                let desc = values["description"] ?? ""
                onSave(name, desc, pickedURL, removeCover)
            },
            onCancel: onCancel,
        ))
    }

    private func presentNativeFallback(_ request: GlidifyDialogRequest) {
        let alert = NSAlert()
        alert.messageText = request.title
        if let msg = request.message, !msg.isEmpty {
            alert.informativeText = msg
        }
        alert.addButton(withTitle: request.primaryTitle)
        alert.addButton(withTitle: request.cancelTitle)
        if request.isDestructive {
            alert.buttons.first?.hasDestructiveAction = true
        }
        var inputs: [String: NSTextField] = [:]
        if !request.fields.isEmpty {
            let height = CGFloat(request.fields.count) * 32 - 8
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: height))
            for (idx, field) in request.fields.enumerated() {
                let y = height - CGFloat(idx + 1) * 24 - CGFloat(idx) * 8
                let tf = NSTextField(frame: NSRect(x: 0, y: y, width: 280, height: 24))
                tf.placeholderString = field.placeholder
                tf.stringValue = field.initialValue
                box.addSubview(tf)
                inputs[field.key] = tf
            }
            alert.accessoryView = box
        }
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            var values: [String: String] = [:]
            for (k, tf) in inputs { values[k] = tf.stringValue }
            request.onPrimary(values, nil, false)
        } else {
            request.onCancel?()
        }
    }
}

// MARK: - SwiftUI Bridge

struct GlidifyDialogOverlay: NSViewRepresentable {
    let request: GlidifyDialogRequest

    func makeNSView(context _: Context) -> GlidifyDialogNSView {
        GlidifyDialogNSView(request: request)
    }

    func updateNSView(_ nsView: GlidifyDialogNSView, context _: Context) {
        if nsView.request.id != request.id {
            nsView.replaceRequest(request)
        }
    }
}

// MARK: - Liquid Glass Dialog View

@MainActor
final class GlidifyDialogNSView: NSView, NSTextFieldDelegate {
    private(set) var request: GlidifyDialogRequest

    private let backdropLayer = CALayer()
    private let cardShadowView = NSView()
    private let glassView: NSView
    private let contentView = FlippedDialogContentView()
    private let innerBorderLayer = CALayer()

    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let messageLabel = NSTextField(wrappingLabelWithString: "")

    private var fieldContainers: [(key: String, requiresNonEmpty: Bool, container: GlidifyGlassTextField)] = []

    private var coverPreviewView: NSImageView?
    private var coverChangeButton: GlidifyGlassDialogButton?
    private var coverRemoveButton: GlidifyGlassDialogButton?
    private var coverLoadTask: Task<Void, Never>?
    private var pendingCoverURL: URL?
    private var removeCoverRequested = false
    private var coverPlaceholder: NSImage?

    private let cancelButton: GlidifyGlassDialogButton
    private let primaryButton: GlidifyGlassDialogButton

    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var pointerMonitor: Any?
    private weak var previousFirstResponder: NSResponder?
    private var previousAcceptsMouseMoved = false
    private var didAnimateIn = false
    private var isDismissing = false
    private var isDark = true
    private var cardSize = NSSize(width: 344, height: 180)
    private var coverLoadToken = UUID()

    private static let cardCornerRadius: CGFloat = 28
    private static let horizontalPadding: CGFloat = 24
    private static let topPadding: CGFloat = 24
    private static let bottomPadding: CGFloat = 22
    private static let fieldHeight: CGFloat = 38
    private static let buttonHeight: CGFloat = 38
    private static let coverSize: CGFloat = 112

    override var isFlipped: Bool { true }

    init(request: GlidifyDialogRequest) {
        self.request = request

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = Self.cardCornerRadius
            glass.wantsLayer = true
            glassView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = Self.cardCornerRadius
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            glassView = vev
        }

        cancelButton = GlidifyGlassDialogButton(title: request.cancelTitle, style: .secondary, height: Self.buttonHeight)
        primaryButton = GlidifyGlassDialogButton(
            title: request.primaryTitle,
            style: request.isDestructive ? .destructive : .primary,
            height: Self.buttonHeight,
        )

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        setupHierarchy()
        rebuildBody()
        updateAppearance()

        GlidifyDialogCenter.shared.registerDismissHandler { [weak self] id in
            guard let self, self.request.id == id else { return }
            self.dismissAnimated(triggerCancel: false)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        coverLoadTask?.cancel()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        if let pointerMonitor { NSEvent.removeMonitor(pointerMonitor) }
    }

    func replaceRequest(_ next: GlidifyDialogRequest) {
        coverLoadTask?.cancel()
        request = next
        pendingCoverURL = nil
        removeCoverRequested = false
        isDismissing = false
        cancelButton.setTitle(next.cancelTitle)
        primaryButton.setTitle(next.primaryTitle)
        primaryButton.setStyle(next.isDestructive ? .destructive : .primary)
        rebuildBody()
        updateAppearance()
        needsLayout = true
        layoutSubtreeIfNeeded()
        if window != nil {
            installMonitors()
            animateIn()
        }
    }

    private func setupHierarchy() {
        backdropLayer.opacity = 0
        layer?.addSublayer(backdropLayer)

        cardShadowView.wantsLayer = true
        cardShadowView.layer?.backgroundColor = NSColor.clear.cgColor
        cardShadowView.layer?.masksToBounds = false
        cardShadowView.layer?.shadowColor = NSColor.black.cgColor
        cardShadowView.layer?.shadowOpacity = 0.34
        cardShadowView.layer?.shadowRadius = 34
        cardShadowView.layer?.shadowOffset = CGSize(width: 0, height: -14)
        cardShadowView.layer?.opacity = 0
        addSubview(cardShadowView)

        cardShadowView.addSubview(glassView)

        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = Self.cardCornerRadius
        contentView.layer?.cornerCurve = .continuous
        contentView.layer?.masksToBounds = true
        cardShadowView.addSubview(contentView)

        innerBorderLayer.cornerRadius = Self.cardCornerRadius
        innerBorderLayer.cornerCurve = .continuous
        innerBorderLayer.borderWidth = 0.75
        innerBorderLayer.backgroundColor = NSColor.clear.cgColor
        cardShadowView.layer?.addSublayer(innerBorderLayer)

        titleLabel.font = .systemFont(ofSize: 16.5, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        contentView.addSubview(titleLabel)

        messageLabel.font = .systemFont(ofSize: 13.0, weight: .regular)
        messageLabel.maximumNumberOfLines = 4
        messageLabel.lineBreakMode = .byWordWrapping
        messageLabel.isEditable = false
        messageLabel.isSelectable = false
        contentView.addSubview(messageLabel)

        cancelButton.onClick = { [weak self] in
            self?.dismissAnimated(triggerCancel: true)
        }
        primaryButton.onClick = { [weak self] in
            self?.submitPrimary()
        }
        contentView.addSubview(cancelButton)
        contentView.addSubview(primaryButton)
    }

    private func rebuildBody() {
        for item in fieldContainers {
            item.container.removeFromSuperview()
        }
        fieldContainers.removeAll()

        coverPreviewView?.removeFromSuperview()
        coverPreviewView = nil
        coverChangeButton?.removeFromSuperview()
        coverChangeButton = nil
        coverRemoveButton?.removeFromSuperview()
        coverRemoveButton = nil
        coverLoadTask?.cancel()

        titleLabel.stringValue = request.title
        if let message = request.message, !message.isEmpty {
            messageLabel.stringValue = message
            messageLabel.isHidden = false
        } else {
            messageLabel.stringValue = ""
            messageLabel.isHidden = true
        }

        if let editor = request.coverEditor {
            let preview = NSImageView()
            preview.wantsLayer = true
            preview.layer?.cornerRadius = 12
            preview.layer?.cornerCurve = .continuous
            preview.layer?.masksToBounds = true
            preview.layer?.borderWidth = 0.75
            preview.imageScaling = .scaleProportionallyUpOrDown
            preview.setAccessibilityLabel(editor.changeTitle)

            let click = NSClickGestureRecognizer(target: self, action: #selector(handlePickCover))
            preview.addGestureRecognizer(click)

            contentView.addSubview(preview)
            coverPreviewView = preview

            let changeBtn = GlidifyGlassDialogButton(title: editor.changeTitle, style: .secondary, height: 28, fontSize: 12)
            changeBtn.onClick = { [weak self] in self?.handlePickCover() }
            contentView.addSubview(changeBtn)
            coverChangeButton = changeBtn

            let removeBtn = GlidifyGlassDialogButton(title: editor.removeTitle, style: .secondary, height: 28, fontSize: 12)
            removeBtn.isEnabled = editor.hasExistingCover
            removeBtn.onClick = { [weak self] in self?.handleRemoveCover() }
            contentView.addSubview(removeBtn)
            coverRemoveButton = removeBtn
        }

        for field in request.fields {
            let tf = GlidifyGlassTextField(
                placeholder: field.placeholder,
                initialValue: field.initialValue,
                fontSize: 13.5,
                delegate: self,
            )
            tf.onSubmit = { [weak self] in self?.submitPrimary() }
            tf.onCancel = { [weak self] in self?.dismissAnimated(triggerCancel: true) }
            contentView.addSubview(tf)
            fieldContainers.append((key: field.key, requiresNonEmpty: field.requiresNonEmpty, container: tf))
        }

        if fieldContainers.count >= 2 {
            for i in 0 ..< fieldContainers.count {
                let next = fieldContainers[(i + 1) % fieldContainers.count]
                fieldContainers[i].container.textField.nextKeyView = next.container.textField
            }
        }

        updatePrimaryEnabled()
        loadInitialCoverIfNeeded()
        layoutCard()
    }

    private func loadInitialCoverIfNeeded() {
        guard let editor = request.coverEditor, let preview = coverPreviewView else { return }
        let ph = AppKitArtworkCache.placeholder(
            size: Self.coverSize,
            cornerRadius: 12,
            isDark: isDark,
            symbolName: editor.placeholderSymbol,
        )
        coverPlaceholder = ph
        preview.image = ph

        guard let url = editor.initialURL else { return }
        let token = UUID()
        coverLoadToken = token
        if let cached = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: Int(Self.coverSize * 2)) {
            preview.image = cached
            return
        }
        coverLoadTask = Task { @MainActor [weak self, weak preview] in
            let loaded = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: Int(Self.coverSize * 2))
            guard let self, self.coverLoadToken == token, !self.removeCoverRequested, self.pendingCoverURL == nil else { return }
            if let loaded {
                preview?.image = loaded
            }
        }
    }

    @objc private func handlePickCover() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let apply: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.pendingCoverURL = url
            self.removeCoverRequested = false
            if let img = NSImage(contentsOf: url) {
                self.coverPreviewView?.image = img
            }
            self.coverRemoveButton?.isEnabled = true
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: apply)
        } else {
            apply(panel.runModal())
        }
    }

    private func handleRemoveCover() {
        pendingCoverURL = nil
        removeCoverRequested = true
        coverPreviewView?.image = coverPlaceholder
        coverRemoveButton?.isEnabled = false
    }

    private func updateAppearance() {
        let match = (window?.effectiveAppearance ?? effectiveAppearance).bestMatch(from: [.darkAqua, .aqua])
        isDark = match == .darkAqua

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        }

        backdropLayer.backgroundColor = NSColor.black.withAlphaComponent(isDark ? 0.24 : 0.14).cgColor
        contentView.layer?.backgroundColor = (isDark ? NSColor(white: 0.08, alpha: 0.14) : NSColor(white: 1.0, alpha: 0.12)).cgColor
        innerBorderLayer.borderColor = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(isDark ? 0.16 : 0.09).cgColor
        cardShadowView.layer?.shadowOpacity = isDark ? 0.36 : 0.20

        titleLabel.textColor = isDark ? NSColor.white.withAlphaComponent(0.95) : NSColor.black.withAlphaComponent(0.90)
        messageLabel.textColor = isDark ? NSColor.white.withAlphaComponent(0.68) : NSColor.black.withAlphaComponent(0.62)

        if let preview = coverPreviewView {
            preview.layer?.borderColor = (isDark ? NSColor.white : NSColor.black)
                .withAlphaComponent(isDark ? 0.14 : 0.08).cgColor
            if let editor = request.coverEditor {
                let ph = AppKitArtworkCache.placeholder(
                    size: Self.coverSize,
                    cornerRadius: 12,
                    isDark: isDark,
                    symbolName: editor.placeholderSymbol,
                )
                coverPlaceholder = ph
                if pendingCoverURL == nil && (removeCoverRequested || editor.initialURL == nil) {
                    preview.image = ph
                }
            }
        }

        for item in fieldContainers {
            item.container.applyAppearance(isDark: isDark)
        }
        coverChangeButton?.applyAppearance(isDark: isDark)
        coverRemoveButton?.applyAppearance(isDark: isDark)
        cancelButton.applyAppearance(isDark: isDark)
        primaryButton.applyAppearance(isDark: isDark)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            removeMonitors()
            return
        }
        if !didAnimateIn {
            previousFirstResponder = window.firstResponder
            previousAcceptsMouseMoved = window.acceptsMouseMovedEvents
            window.acceptsMouseMovedEvents = true
            updateAppearance()
            installMonitors()
            NSCursor.arrow.set()
            window.invalidateCursorRects(for: self)
            layoutCard()
            animateIn()
        }
    }

    private func installMonitors() {
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, !self.isDismissing else { return event }
                if event.window !== self.window { return event }
                // Let NSOpenPanel or child sheets receive keys when presented above the dialog.
                if let attached = self.window?.attachedSheet, attached.isVisible { return event }
                switch event.keyCode {
                case 53: // Esc
                    self.dismissAnimated(triggerCancel: true)
                    return nil
                case 36, 76: // Return / Enter
                    if self.primaryButton.isEnabled {
                        self.submitPrimary()
                        return nil
                    }
                    return event
                default:
                    return event
                }
            }
        }
        if clickMonitor == nil {
            clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard let self, !self.isDismissing, event.window === self.window else { return event }
                if let attached = self.window?.attachedSheet, attached.isVisible { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                if !self.cardShadowView.frame.contains(local) {
                    self.dismissAnimated(triggerCancel: true)
                    return nil
                }
                return event
            }
        }
        if pointerMonitor == nil {
            // Swallow background hover, cursor changes, and scroll so nothing behind the dialog reacts until closed.
            let mask: NSEvent.EventTypeMask = [.mouseEntered, .mouseExited, .mouseMoved, .cursorUpdate, .scrollWheel]
            pointerMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if let evWin = event.window, evWin !== window { return event }
                if let attached = window.attachedSheet, attached.isVisible { return event }
                switch event.type {
                case .mouseEntered, .mouseExited, .cursorUpdate:
                    if let ownerView = event.trackingArea?.owner as? NSView, ownerView.isDescendant(of: self) {
                        return event
                    }
                    if event.type == .cursorUpdate {
                        NSCursor.arrow.set()
                    }
                    return nil
                case .mouseMoved:
                    let ptInContent = self.contentView.convert(event.locationInWindow, from: nil)
                    let overInput = self.fieldContainers.contains { $0.container.frame.contains(ptInContent) }
                    // Hit-test dialog buttons deterministically from untransformed layout frames so
                    // spring scale transforms and swallowed mouseMoved events never miss or stick hover.
                    for button in self.dialogButtons {
                        let ptInButton = button.superview?.convert(event.locationInWindow, from: nil) ?? ptInContent
                        let hovered = !self.isDismissing && button.isEnabled && button.frame.contains(ptInButton)
                        button.setHovered(hovered)
                    }
                    if !overInput {
                        NSCursor.arrow.set()
                        return nil
                    }
                    return event
                case .scrollWheel:
                    let local = self.convert(event.locationInWindow, from: nil)
                    return self.cardShadowView.frame.contains(local) ? event : nil
                default:
                    return event
                }
            }
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .arrow)
    }

    private var dialogButtons: [GlidifyGlassDialogButton] {
        var list: [GlidifyGlassDialogButton] = [cancelButton, primaryButton]
        if let coverChangeButton { list.append(coverChangeButton) }
        if let coverRemoveButton { list.append(coverRemoveButton) }
        return list
    }

    private func removeMonitors() {
        for button in dialogButtons {
            button.setHovered(false)
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        if let pointerMonitor {
            NSEvent.removeMonitor(pointerMonitor)
            self.pointerMonitor = nil
        }
    }

    // MARK: - Layout

    private var desiredCardWidth: CGFloat {
        if request.coverEditor != nil { return 444 }
        if !request.fields.isEmpty { return 372 }
        return 348
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = bounds
        CATransaction.commit()
        layoutCard()
    }

    private func layoutCard() {
        let w = desiredCardWidth
        let innerW = w - Self.horizontalPadding * 2
        var y = Self.topPadding

        let titleH = measuredHeight(of: titleLabel, width: innerW, minHeight: 20)
        titleLabel.frame = NSRect(x: Self.horizontalPadding, y: y, width: innerW, height: titleH)
        y += titleH

        if !messageLabel.isHidden {
            y += 7
            let msgH = measuredHeight(of: messageLabel, width: innerW, minHeight: 17)
            messageLabel.frame = NSRect(x: Self.horizontalPadding, y: y, width: innerW, height: msgH)
            y += msgH
        }

        if let preview = coverPreviewView, let changeBtn = coverChangeButton, let removeBtn = coverRemoveButton {
            y += 18
            let bodyTop = y
            preview.frame = NSRect(x: Self.horizontalPadding, y: bodyTop, width: Self.coverSize, height: Self.coverSize)

            let rightX = Self.horizontalPadding + Self.coverSize + 14
            let rightW = w - Self.horizontalPadding - rightX
            var fy = bodyTop
            for item in fieldContainers {
                item.container.frame = NSRect(x: rightX, y: fy, width: rightW, height: 34)
                fy += 34 + 8
            }

            let rowY = bodyTop + Self.coverSize - 28
            let gap: CGFloat = 8
            let changeW = min(rightW - 88 - gap, max(ceil(changeBtn.preferredWidth), (rightW - gap) * 0.56))
            let remW = max(72, rightW - changeW - gap)
            changeBtn.frame = NSRect(x: rightX, y: rowY, width: changeW, height: 28)
            removeBtn.frame = NSRect(x: rightX + changeW + gap, y: rowY, width: remW, height: 28)

            y = bodyTop + Self.coverSize
        } else if !fieldContainers.isEmpty {
            y += 16
            for (idx, item) in fieldContainers.enumerated() {
                item.container.frame = NSRect(x: Self.horizontalPadding, y: y, width: innerW, height: Self.fieldHeight)
                y += Self.fieldHeight
                if idx < fieldContainers.count - 1 { y += 10 }
            }
        }

        y += 22
        let btnGap: CGFloat = 10
        let btnW = (innerW - btnGap) * 0.5
        cancelButton.frame = NSRect(x: Self.horizontalPadding, y: y, width: btnW, height: Self.buttonHeight)
        primaryButton.frame = NSRect(x: Self.horizontalPadding + btnW + btnGap, y: y, width: btnW, height: Self.buttonHeight)
        y += Self.buttonHeight + Self.bottomPadding

        cardSize = NSSize(width: w, height: y)

        let bx = ((bounds.width - w) * 0.5).rounded()
        let by = ((bounds.height - y) * 0.44).rounded()
        cardShadowView.frame = NSRect(x: bx, y: by, width: w, height: y)

        let localBounds = NSRect(origin: .zero, size: cardSize)
        glassView.frame = localBounds
        contentView.frame = localBounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        innerBorderLayer.frame = localBounds
        cardShadowView.layer?.shadowPath = CGPath(
            roundedRect: localBounds,
            cornerWidth: Self.cardCornerRadius,
            cornerHeight: Self.cardCornerRadius,
            transform: nil,
        )
        CATransaction.commit()
    }

    private func measuredHeight(of label: NSTextField, width: CGFloat, minHeight: CGFloat) -> CGFloat {
        guard let cell = label.cell else { return minHeight }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 400))
        return max(minHeight, ceil(size.height))
    }

    // MARK: - Centered Scale & Animations

    private func centeredScaleTransform(_ scale: CGFloat) -> CATransform3D {
        let cx = cardSize.width * 0.5
        let cy = cardSize.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func animateIn() {
        didAnimateIn = true
        let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let backdropFade = CABasicAnimation(keyPath: "opacity")
        backdropFade.fromValue = 0.0
        backdropFade.toValue = 1.0
        backdropFade.duration = 0.22
        backdropFade.timingFunction = easeOut
        backdropLayer.opacity = 1.0
        backdropLayer.add(backdropFade, forKey: "fadeIn")

        guard let cardLayer = cardShadowView.layer else { return }
        let cardFade = CABasicAnimation(keyPath: "opacity")
        cardFade.fromValue = 0.0
        cardFade.toValue = 1.0
        cardFade.duration = 0.16
        cardFade.timingFunction = easeOut
        cardLayer.opacity = 1.0
        cardLayer.add(cardFade, forKey: "cardFadeIn")

        let scaleSpring = CASpringAnimation(keyPath: "transform")
        scaleSpring.fromValue = centeredScaleTransform(0.90)
        scaleSpring.toValue = CATransform3DIdentity
        scaleSpring.mass = 1.0
        scaleSpring.stiffness = MotionTokens.panelSpec.stiffness
        scaleSpring.damping = MotionTokens.panelSpec.damping
        scaleSpring.duration = scaleSpring.settlingDuration
        cardLayer.transform = CATransform3DIdentity
        cardLayer.add(scaleSpring, forKey: "cardScaleIn")

        focusInitialFieldDeferred()
    }

    private func focusInitialFieldDeferred() {
        guard let first = fieldContainers.first?.container.textField else { return }
        DispatchQueue.main.async { [weak self, weak first] in
            guard let self, !self.isDismissing, let first, let win = self.window else { return }
            win.makeFirstResponder(first)
            if let editor = first.currentEditor() {
                editor.selectedRange = NSRange(location: 0, length: first.stringValue.utf16.count)
            }
        }
    }

    private func submitPrimary() {
        guard !isDismissing, primaryButton.isEnabled else { return }
        var values: [String: String] = [:]
        for item in fieldContainers {
            values[item.key] = item.container.textField.stringValue
        }
        let pickedURL = pendingCoverURL
        let removeCover = removeCoverRequested
        let action = request.onPrimary
        dismissAnimated(triggerCancel: false)
        action(values, pickedURL, removeCover)
    }

    private func dismissAnimated(triggerCancel: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        removeMonitors()

        if triggerCancel {
            request.onCancel?()
        }

        let targetId = request.id
        let prevResponder = previousFirstResponder
        let prevMouseMoved = previousAcceptsMouseMoved
        let ease = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

        let bgFade = CABasicAnimation(keyPath: "opacity")
        bgFade.fromValue = backdropLayer.presentation()?.opacity ?? backdropLayer.opacity
        bgFade.toValue = 0.0
        bgFade.duration = 0.18
        bgFade.timingFunction = ease
        backdropLayer.opacity = 0.0
        backdropLayer.add(bgFade, forKey: "fadeOut")

        if let cardLayer = cardShadowView.layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = cardLayer.presentation()?.opacity ?? cardLayer.opacity
            fade.toValue = 0.0
            fade.duration = 0.16
            fade.timingFunction = ease
            cardLayer.opacity = 0.0
            cardLayer.add(fade, forKey: "cardFadeOut")

            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = cardLayer.presentation()?.transform ?? cardLayer.transform
            scale.toValue = centeredScaleTransform(0.94)
            scale.duration = 0.18
            scale.timingFunction = ease
            cardLayer.transform = centeredScaleTransform(0.94)
            cardLayer.add(scale, forKey: "cardScaleOut")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.19) { [weak self] in
            if let self, self.request.id == targetId, let win = self.window {
                win.acceptsMouseMovedEvents = prevMouseMoved
                if let prevResponder, win.firstResponder !== prevResponder {
                    win.makeFirstResponder(prevResponder)
                }
            }
            GlidifyDialogCenter.shared.finishDismiss(for: targetId)
        }
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidChange(_: Notification) {
        updatePrimaryEnabled()
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if primaryButton.isEnabled { submitPrimary() }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismissAnimated(triggerCancel: true)
            return true
        }
        return false
    }

    private func updatePrimaryEnabled() {
        let valid = fieldContainers.allSatisfy { item in
            !item.requiresNonEmpty || !item.container.textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        primaryButton.isEnabled = valid
    }
}

// MARK: - Flipped Content Container

@MainActor
private final class FlippedDialogContentView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Glass Text Field

@MainActor
private final class GlidifyGlassTextField: NSView {
    let textField = NSTextField()
    private let borderLayer = CALayer()
    private let fillLayer = CALayer()
    private var isDark = true
    private var isFocused = false
    private var focusObservers: [NSObjectProtocol] = []

    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?

    override var isFlipped: Bool { true }

    init(placeholder: String, initialValue: String, fontSize: CGFloat, delegate: NSTextFieldDelegate) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false

        fillLayer.cornerRadius = 11
        fillLayer.cornerCurve = .continuous
        layer?.addSublayer(fillLayer)

        borderLayer.cornerRadius = 11
        borderLayer.cornerCurve = .continuous
        borderLayer.borderWidth = 0.75
        borderLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(borderLayer)

        textField.isBordered = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.font = .systemFont(ofSize: fontSize, weight: .regular)
        textField.usesSingleLineMode = true
        textField.cell?.isScrollable = true
        textField.cell?.wraps = false
        textField.placeholderString = placeholder
        textField.stringValue = initialValue
        textField.delegate = delegate
        addSubview(textField)

        let nc = NotificationCenter.default
        focusObservers.append(
            nc.addObserver(forName: NSControl.textDidBeginEditingNotification, object: textField, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setFocused(true) }
            },
        )
        focusObservers.append(
            nc.addObserver(forName: NSControl.textDidEndEditingNotification, object: textField, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setFocused(false) }
            },
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for obs in focusObservers { NotificationCenter.default.removeObserver(obs) }
    }

    private func setFocused(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        updateChrome(animated: true)
    }

    func applyAppearance(isDark: Bool) {
        self.isDark = isDark
        textField.textColor = isDark ? .white : .black
        let phColor = (isDark ? NSColor.white : NSColor.black).withAlphaComponent(isDark ? 0.36 : 0.34)
        textField.placeholderAttributedString = NSAttributedString(
            string: textField.placeholderString ?? "",
            attributes: [
                .foregroundColor: phColor,
                .font: textField.font ?? NSFont.systemFont(ofSize: 13.5),
            ],
        )
        updateChrome(animated: false)
    }

    private func updateChrome(animated: Bool) {
        let targetFill = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(isDark ? (isFocused ? 0.11 : 0.07) : (isFocused ? 0.07 : 0.045)).cgColor
        let targetBorder = (isDark ? NSColor.white : NSColor.black)
            .withAlphaComponent(isDark ? (isFocused ? 0.34 : 0.15) : (isFocused ? 0.28 : 0.12)).cgColor
        let targetWidth: CGFloat = isFocused ? 1.0 : 0.75

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(animated ? 0.16 : 0)
        fillLayer.backgroundColor = targetFill
        borderLayer.borderColor = targetBorder
        borderLayer.borderWidth = targetWidth
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.frame = bounds
        borderLayer.frame = bounds
        CATransaction.commit()

        let tfH = ceil((textField.font?.ascender ?? 12) - (textField.font?.descender ?? -4)) + 4
        let tfY = ((bounds.height - tfH) * 0.5).rounded()
        textField.frame = NSRect(x: 12, y: tfY, width: max(20, bounds.width - 24), height: tfH)
    }
}

// MARK: - Native Liquid Glass Capsule Button (matches Overview · Mixes & Radio · All)

@MainActor
private final class GlidifyGlassDialogButton: NSView {
    enum Style {
        case secondary
        case primary
        case destructive
    }

    private var style: Style
    private let glassView: NSView
    private let washView = NSView()
    private let label = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?

    private var isDark = true
    private var isHovered = false
    private var isPressed = false
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled {
                isHovered = false
                isPressed = false
            }
            updateVisualState(animated: true)
        }
    }
    private let height: CGFloat
    private let fontSize: CGFloat
    var onClick: (() -> Void)?

    var preferredWidth: CGFloat {
        ceil(label.intrinsicContentSize.width) + 26
    }

    override var isFlipped: Bool { true }

    init(title: String, style: Style, height: CGFloat, fontSize: CGFloat = 13.5) {
        self.style = style
        self.height = height
        self.fontSize = fontSize

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = nil
            glass.cornerRadius = height * 0.5
            glass.wantsLayer = true
            glassView = glass
        } else {
            let vev = NSVisualEffectView()
            vev.material = .hudWindow
            vev.blendingMode = .withinWindow
            vev.state = .active
            vev.wantsLayer = true
            vev.layer?.cornerRadius = height * 0.5
            vev.layer?.cornerCurve = .continuous
            vev.layer?.masksToBounds = true
            glassView = vev
        }

        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        addSubview(glassView)

        washView.wantsLayer = true
        washView.layer?.cornerRadius = height * 0.5
        washView.layer?.cornerCurve = .continuous
        washView.layer?.masksToBounds = true
        addSubview(washView)

        label.stringValue = title
        label.alignment = .center
        label.font = .systemFont(ofSize: fontSize, weight: style == .secondary ? .medium : .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.wantsLayer = true
        addSubview(label)

        updateVisualState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ title: String) {
        label.stringValue = title
        needsLayout = true
    }

    func setStyle(_ style: Style) {
        self.style = style
        label.font = .systemFont(ofSize: fontSize, weight: style == .secondary ? .medium : .semibold)
        updateVisualState(animated: false)
    }

    func applyAppearance(isDark: Bool) {
        self.isDark = isDark
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        }
        updateVisualState(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil,
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func layout() {
        super.layout()
        let radius = bounds.height * 0.5
        glassView.frame = bounds
        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.cornerRadius = radius
        } else {
            glassView.layer?.cornerRadius = radius
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        washView.frame = bounds
        washView.layer?.cornerRadius = radius
        CATransaction.commit()

        let textH = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(x: 10, y: ((bounds.height - textH) * 0.5).rounded(), width: max(0, bounds.width - 20), height: textH)
    }

    func setHovered(_ hovered: Bool) {
        let next = isEnabled && hovered
        guard next != isHovered else { return }
        isHovered = next
        if !next {
            isPressed = false
        }
        updateVisualState(animated: true)
    }

    override func mouseEntered(with _: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with _: NSEvent) {
        isPressed = false
        setHovered(false)
    }

    override func mouseDown(with _: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        updateVisualState(animated: true)
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let wasPressed = isPressed
        isPressed = false
        let local = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(local)
        isHovered = inside
        updateVisualState(animated: true)
        if wasPressed && inside {
            onClick?()
        }
    }

    private func centeredTransform(_ scale: CGFloat) -> CATransform3D {
        guard scale != 1 else { return CATransform3DIdentity }
        let cx = bounds.width * 0.5
        let cy = bounds.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func updateVisualState(animated: Bool) {
        let hot = isEnabled && isHovered
        let washColor: NSColor
        let glassTint: NSColor?
        let baseTextColor: NSColor
        let targetTextOpacity: Float

        switch style {
        case .secondary:
            glassTint = nil
            if isDark {
                washColor = NSColor.white.withAlphaComponent(hot ? 0.08 : 0.0)
                baseTextColor = .white
                targetTextOpacity = isEnabled ? (hot ? 0.96 : 0.78) : 0.36
            } else {
                washColor = NSColor.black.withAlphaComponent(hot ? 0.05 : 0.0)
                baseTextColor = .black
                targetTextOpacity = isEnabled ? (hot ? 0.92 : 0.74) : 0.34
            }

        case .primary:
            glassTint = nil
            if isDark {
                washColor = NSColor.white.withAlphaComponent(isEnabled ? (hot ? 0.22 : 0.16) : 0.08)
                baseTextColor = .white
                targetTextOpacity = isEnabled ? 0.98 : 0.42
            } else {
                washColor = NSColor.black.withAlphaComponent(isEnabled ? (hot ? 0.15 : 0.10) : 0.05)
                baseTextColor = .black
                targetTextOpacity = isEnabled ? 0.96 : 0.38
            }

        case .destructive:
            let red = NSColor.systemRed
            glassTint = red.withAlphaComponent(isDark ? 0.30 : 0.20)
            if isDark {
                washColor = red.withAlphaComponent(hot ? 0.18 : 0.08)
                baseTextColor = NSColor(calibratedRed: 1.0, green: 0.92, blue: 0.92, alpha: 1.0)
                targetTextOpacity = isEnabled ? 1.0 : 0.42
            } else {
                washColor = red.withAlphaComponent(hot ? 0.12 : 0.05)
                baseTextColor = red.blended(withFraction: 0.22, of: .black) ?? red
                targetTextOpacity = isEnabled ? 0.96 : 0.38
            }
        }

        if #available(macOS 26.0, *), !GlidifyPlatform.forceSequoiaUI, let g = glassView as? NSGlassEffectView {
            g.tintColor = glassTint
        }

        label.textColor = baseTextColor

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(animated ? 0.18 : 0)
        washView.layer?.backgroundColor = washColor.cgColor
        CATransaction.commit()

        let targetGlassAlpha: CGFloat = isEnabled ? 1.0 : 0.62
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                glassView.animator().alphaValue = targetGlassAlpha
            }
        } else {
            glassView.alphaValue = targetGlassAlpha
        }

        if animated, let lblLayer = label.layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = lblLayer.presentation()?.opacity ?? lblLayer.opacity
            fade.toValue = targetTextOpacity
            fade.duration = 0.18
            lblLayer.opacity = targetTextOpacity
            lblLayer.add(fade, forKey: "labelHover")
        } else {
            label.layer?.opacity = targetTextOpacity
        }

        let targetScale: CGFloat = isPressed ? 0.965 : (hot ? 1.022 : 1.0)
        if let btnLayer = layer {
            if animated {
                let spring = CASpringAnimation(keyPath: "transform")
                spring.fromValue = btnLayer.presentation()?.transform ?? btnLayer.transform
                spring.toValue = centeredTransform(targetScale)
                spring.mass = 1.0
                spring.stiffness = MotionTokens.hoverSpec.stiffness
                spring.damping = MotionTokens.hoverSpec.damping
                spring.duration = spring.settlingDuration
                btnLayer.transform = centeredTransform(targetScale)
                btnLayer.add(spring, forKey: "btnScale")
            } else {
                btnLayer.transform = centeredTransform(targetScale)
            }
        }
    }
}
