//
//  ArtworkLightbox.swift
//  Glidify
//
//  Full-window artwork lightbox presented as a borderless child NSPanel above the parent
//  window so it renders cleanly over SwiftUI NSHostingView, NSGlassEffectView, and native
//  fullscreen spaces with a calm dead-center crossfade + subtle scale using a plain CALayer.
//

import AppKit
import QuartzCore

@MainActor
final class ArtworkLightbox {
    private static var activeController: ArtworkLightboxPanelController?

    static var isPresented: Bool { activeController != nil }

    static func dismiss(animated: Bool = true) {
        guard let controller = activeController else { return }
        activeController = nil
        controller.dismiss(animated: animated)
    }

    static func present(
        title: String,
        subtitle: String,
        images: ImageSet,
        placeholderImage: NSImage?,
        sourceView: NSView?,
        editTitle: String? = nil,
        onEdit: (() -> Void)? = nil,
    ) {
        dismiss(animated: false)
        guard let parentWindow = sourceView?.window ?? NSApp.mainWindow ?? NSApp.keyWindow else {
            return
        }

        let contentScreenRect: NSRect = if let cv = parentWindow.contentView {
            parentWindow.convertToScreen(cv.convert(cv.bounds, to: nil))
        } else {
            parentWindow.frame
        }

        let controller = ArtworkLightboxPanelController(
            parentWindow: parentWindow,
            panelFrame: contentScreenRect,
            title: title,
            subtitle: subtitle,
            highResURL: images.url(for: 640, scale: 2.0),
            placeholderImage: placeholderImage,
            editTitle: editTitle,
            onEdit: onEdit,
            onDismissed: { ctrl in
                if activeController === ctrl { activeController = nil }
            },
        )
        activeController = controller
        controller.present()
    }
}

@MainActor
private final class ArtworkLightboxPanelController {
    private weak var parentWindow: NSWindow?
    private let panel: NSPanel
    private let rootView: ArtworkLightboxView
    private var resizeObserver: NSObjectProtocol?
    private var moveObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var isDismissing = false
    private let onDismissed: (ArtworkLightboxPanelController) -> Void

    init(
        parentWindow: NSWindow,
        panelFrame: NSRect,
        title: String,
        subtitle: String,
        highResURL: URL?,
        placeholderImage: NSImage?,
        editTitle: String?,
        onEdit: (() -> Void)?,
        onDismissed: @escaping (ArtworkLightboxPanelController) -> Void,
    ) {
        self.parentWindow = parentWindow
        self.onDismissed = onDismissed

        panel = NSPanel(
            contentRect: panelFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false,
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.collectionBehavior = [.transient, .moveToActiveSpace]

        rootView = ArtworkLightboxView(
            frame: NSRect(origin: .zero, size: panelFrame.size),
            title: title,
            subtitle: subtitle,
            highResURL: highResURL,
            placeholderImage: placeholderImage,
            editTitle: editTitle,
            onEdit: onEdit,
        )
        panel.contentView = rootView
        panel.alphaValue = 0
    }

    func present() {
        parentWindow?.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard self != nil else { return event }
            if event.keyCode == 53 || event.keyCode == 49 {
                ArtworkLightbox.dismiss(animated: true)
                return nil
            }
            return event
        }

        if let parentWindow {
            let syncFrame: () -> Void = { [weak self, weak parentWindow] in
                guard let self, let parentWindow else { return }
                let nextRect: NSRect = if let cv = parentWindow.contentView {
                    parentWindow.convertToScreen(cv.convert(cv.bounds, to: nil))
                } else {
                    parentWindow.frame
                }
                self.panel.setFrame(nextRect, display: true)
            }
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: parentWindow,
                queue: .main,
            ) { _ in MainActor.assumeIsolated { syncFrame() } }
            moveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: parentWindow,
                queue: .main,
            ) { _ in MainActor.assumeIsolated { syncFrame() } }
        }

        rootView.preparePresent()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.42
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.30, 0.0, 0.20, 1.0)
            panel.animator().alphaValue = 1.0
        }
        rootView.animateToFinal()
    }

    func dismiss(animated: Bool) {
        guard !isDismissing else { return }
        isDismissing = true
        rootView.cancelTasks()
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resizeObserver {
            NotificationCenter.default.removeObserver(resizeObserver)
            self.resizeObserver = nil
        }
        if let moveObserver {
            NotificationCenter.default.removeObserver(moveObserver)
            self.moveObserver = nil
        }

        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.parentWindow?.removeChildWindow(self.panel)
            self.panel.orderOut(nil)
            self.onDismissed(self)
        }

        if animated {
            rootView.animateOut()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.55, 1.0)
                panel.animator().alphaValue = 0.0
            } completionHandler: {
                MainActor.assumeIsolated { finish() }
            }
        } else {
            finish()
        }
    }
}

@MainActor
private final class ArtworkLightboxView: NSView {
    private let backdropView = NSVisualEffectView()
    private let dimLayer = CALayer()
    private let artHostView = NSView()
    // Plain CALayer (not NSViewBackingLayer) so macOS 27 keeps anchorPoint (0.5, 0.5) dead center.
    private let artContainerLayer = CALayer()
    private let imageLayer = CALayer()
    private let captionStack = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var editButton: NSButton?

    private let onEdit: (() -> Void)?
    private var imageTask: Task<Void, Never>?
    private var hasPresented = false

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    init(
        frame: NSRect,
        title: String,
        subtitle: String,
        highResURL: URL?,
        placeholderImage: NSImage?,
        editTitle: String?,
        onEdit: (() -> Void)?,
    ) {
        self.onEdit = onEdit
        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        backdropView.frame = bounds
        backdropView.autoresizingMask = [.width, .height]
        backdropView.material = .hudWindow
        backdropView.blendingMode = .behindWindow
        backdropView.state = .active
        backdropView.appearance = NSAppearance(named: .darkAqua)
        backdropView.wantsLayer = true
        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(0.66).cgColor
        dimLayer.frame = backdropView.bounds
        backdropView.layer?.addSublayer(dimLayer)
        addSubview(backdropView)

        artHostView.wantsLayer = true
        artHostView.layer?.backgroundColor = NSColor.clear.cgColor
        artHostView.layer?.masksToBounds = false

        artContainerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        artContainerLayer.masksToBounds = false
        artContainerLayer.shadowColor = NSColor.black.cgColor
        artContainerLayer.shadowOpacity = 0.52
        artContainerLayer.shadowRadius = 36
        artContainerLayer.shadowOffset = CGSize(width: 0, height: -12)

        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        imageLayer.cornerRadius = 22
        imageLayer.cornerCurve = .continuous
        imageLayer.borderWidth = 0.75
        imageLayer.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        imageLayer.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        if let placeholderImage {
            setImageContents(placeholderImage)
        }
        artContainerLayer.addSublayer(imageLayer)
        artHostView.layer?.addSublayer(artContainerLayer)
        addSubview(artHostView)

        captionStack.wantsLayer = true
        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        captionStack.addSubview(titleLabel)

        subtitleLabel.stringValue = subtitle
        subtitleLabel.font = .systemFont(ofSize: 12.5, weight: .regular)
        subtitleLabel.textColor = NSColor.white.withAlphaComponent(0.64)
        subtitleLabel.alignment = .center
        subtitleLabel.lineBreakMode = .byTruncatingTail
        captionStack.addSubview(subtitleLabel)
        addSubview(captionStack)

        closeButton.wantsLayer = true
        closeButton.isBordered = false
        closeButton.title = ""
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        closeButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        closeButton.layer?.cornerRadius = 17
        closeButton.layer?.borderWidth = 0.75
        closeButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        closeButton.target = self
        closeButton.action = #selector(handleClose)
        closeButton.setAccessibilityLabel("Close")
        addSubview(closeButton)

        if let editTitle, onEdit != nil {
            let btn = NSButton()
            btn.wantsLayer = true
            btn.isBordered = false
            btn.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold))
            btn.imagePosition = .imageLeading
            btn.contentTintColor = NSColor.white.withAlphaComponent(0.94)
            btn.attributedTitle = NSAttributedString(
                string: " " + editTitle,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
                    .foregroundColor: NSColor.white.withAlphaComponent(0.94),
                ],
            )
            btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
            btn.layer?.cornerRadius = 15
            btn.layer?.cornerCurve = .continuous
            btn.layer?.borderWidth = 0.75
            btn.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            btn.target = self
            btn.action = #selector(handleEdit)
            addSubview(btn)
            editButton = btn
        }

        layoutElements()

        if let highResURL {
            loadHighRes(url: highResURL)
        }
    }

    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .arrow)
    }

    override func layout() {
        super.layout()
        if hasPresented {
            layoutElements()
        }
    }

    private func targetArtworkRect() -> NSRect {
        let topPad: CGFloat = 68
        let bottomReserve: CGFloat = editButton != nil ? 124 : 84
        let availW = max(120, bounds.width - 96)
        let availH = max(120, bounds.height - topPad - bottomReserve)
        let side = min(availW, availH, 540).rounded()
        let x = ((bounds.width - side) * 0.5).rounded()
        let y = (topPad + (availH - side) * 0.5).rounded()
        return NSRect(x: x, y: y, width: side, height: side)
    }

    private func layoutElements() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropView.frame = bounds
        dimLayer.frame = backdropView.bounds

        let artRect = targetArtworkRect()
        artHostView.frame = artRect
        let localBounds = CGRect(origin: .zero, size: artRect.size)
        artContainerLayer.bounds = localBounds
        artContainerLayer.position = CGPoint(x: localBounds.midX, y: localBounds.midY)
        imageLayer.frame = localBounds
        artContainerLayer.shadowPath = CGPath(
            roundedRect: localBounds,
            cornerWidth: 22,
            cornerHeight: 22,
            transform: nil,
        )

        let capW = min(bounds.width - 48, max(280, artRect.width))
        let capY = artRect.maxY + 18
        captionStack.frame = NSRect(x: (bounds.width - capW) * 0.5, y: capY, width: capW, height: 42)
        titleLabel.frame = NSRect(x: 0, y: 0, width: capW, height: 22)
        subtitleLabel.frame = NSRect(x: 0, y: 23, width: capW, height: 17)

        closeButton.frame = NSRect(x: bounds.width - 54, y: 20, width: 34, height: 34)

        if let editButton {
            let textW = editButton.attributedTitle.size().width
            let btnW = max(120, textW + 42).rounded()
            editButton.frame = NSRect(x: (bounds.width - btnW) * 0.5, y: captionStack.frame.maxY + 12, width: btnW, height: 30)
        }
        CATransaction.commit()
    }

    private func setImageContents(_ image: NSImage) {
        imageLayer.contentsScale = window?.backingScaleFactor ?? 2.0
        var r = NSRect(origin: .zero, size: image.size)
        imageLayer.contents = image.cgImage(forProposedRect: &r, context: nil, hints: nil) ?? image
    }

    private func loadHighRes(url: URL) {
        let maxPx = 1280
        if let hit = AppKitArtworkCache.cachedImage(for: url, maxPixelSize: maxPx) {
            setImageContents(hit)
            return
        }
        imageTask = Task { @MainActor [weak self] in
            guard let img = await AppKitArtworkCache.loadImage(for: url, maxPixelSize: maxPx),
                  let self,
                  !Task.isCancelled
            else { return }
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.28
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.imageLayer.add(fade, forKey: "highResFade")
            self.setImageContents(img)
        }
    }

    func preparePresent() {
        hasPresented = true
        layoutElements()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artContainerLayer.opacity = 0
        artContainerLayer.transform = CATransform3DMakeScale(0.94, 0.94, 1.0)
        CATransaction.commit()
        captionStack.alphaValue = 0
        closeButton.alphaValue = 0
        editButton?.alphaValue = 0
    }

    func animateToFinal() {
        // Pure dead-center bloom + soft opacity crossfade on a plain CALayer.
        let scaleAnim = CABasicAnimation(keyPath: "transform")
        scaleAnim.fromValue = CATransform3DMakeScale(0.94, 0.94, 1.0)
        scaleAnim.toValue = CATransform3DIdentity
        scaleAnim.duration = 0.46
        scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = 1.0
        opacityAnim.duration = 0.42
        opacityAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.30, 0.0, 0.20, 1.0)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artContainerLayer.opacity = 1.0
        artContainerLayer.transform = CATransform3DIdentity
        artContainerLayer.add(scaleAnim, forKey: "centerBloomScale")
        artContainerLayer.add(opacityAnim, forKey: "centerBloomOpacity")
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.40
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.30, 0.0, 0.20, 1.0)
            captionStack.animator().alphaValue = 1.0
            closeButton.animator().alphaValue = 1.0
            editButton?.animator().alphaValue = 1.0
        }
    }

    func animateOut() {
        let scaleAnim = CABasicAnimation(keyPath: "transform")
        scaleAnim.fromValue = artContainerLayer.presentation()?.transform ?? CATransform3DIdentity
        scaleAnim.toValue = CATransform3DMakeScale(0.96, 0.96, 1.0)
        scaleAnim.duration = 0.28
        scaleAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.55, 1.0)
        scaleAnim.fillMode = .forwards
        scaleAnim.isRemovedOnCompletion = false

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = artContainerLayer.presentation()?.opacity ?? 1.0
        opacityAnim.toValue = 0.0
        opacityAnim.duration = 0.26
        opacityAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.55, 1.0)
        opacityAnim.fillMode = .forwards
        opacityAnim.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artContainerLayer.add(scaleAnim, forKey: "centerExitScale")
        artContainerLayer.add(opacityAnim, forKey: "centerExitOpacity")
        CATransaction.commit()

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.24
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.55, 1.0)
            captionStack.animator().alphaValue = 0.0
            closeButton.animator().alphaValue = 0.0
            editButton?.animator().alphaValue = 0.0
        }
    }

    func cancelTasks() {
        imageTask?.cancel()
    }

    @objc private func handleClose() {
        ArtworkLightbox.dismiss(animated: true)
    }

    @objc private func handleEdit() {
        let cb = onEdit
        ArtworkLightbox.dismiss(animated: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            cb?()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let editButton, editButton.frame.contains(pt) { return }
        if closeButton.frame.contains(pt) { return }
        if !artHostView.frame.contains(pt) {
            ArtworkLightbox.dismiss(animated: true)
        }
    }
}
