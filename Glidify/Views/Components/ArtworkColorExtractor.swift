//
//  ArtworkColorExtractor.swift
//  Spotifly
//
//  Extracts a rich multi-color palette from album artwork for MeshGradient backgrounds
//

import AppKit
import CoreImage
import ImageIO
import SwiftUI

enum ArtworkColorExtractor {
    nonisolated static let defaultPalette: [Color] = [
        Color(red: 0.12, green: 0.12, blue: 0.14),
        Color(red: 0.16, green: 0.16, blue: 0.18),
        Color(red: 0.10, green: 0.10, blue: 0.12),
        Color(red: 0.08, green: 0.08, blue: 0.10),
    ]

    /// Extracts 4 visually distinct dominant colors from an NSImage for animated mesh backdrops.
    static func extractPalette(from image: NSImage) -> [Color] {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return defaultPalette
        }
        return extractPalette(from: cgImage)
    }

    /// Thread-safe palette extraction from raw encoded image data off the main thread.
    nonisolated static func extractPalette(from data: Data) -> [Color] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            return defaultPalette
        }
        return extractPalette(from: cgImage)
    }

    /// Thread-safe CGContext pixel sampling without AppKit bitmap locking or per-pixel NSColor allocations.
    nonisolated static func extractPalette(from cgImage: CGImage) -> [Color] {
        let sampleSize = 24
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ) else {
            return defaultPalette
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        struct Bucket {
            var rSum: Double = 0
            var gSum: Double = 0
            var bSum: Double = 0
            var weightSum: Double = 0
        }

        // Quantize hue+brightness into buckets so distinct regions survive instead of averaging to grey
        var buckets: [Int: Bucket] = [:]
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let a = Double(pixels[idx + 3]) / 255.0
            guard a > 0.5 else { continue }
            let r = min(1.0, Double(pixels[idx]) / (255.0 * a))
            let g = min(1.0, Double(pixels[idx + 1]) / (255.0 * a))
            let b = min(1.0, Double(pixels[idx + 2]) / (255.0 * a))

            let (hue, sat, bri) = rgbToHSB(r: r, g: g, b: b)

            // Prioritize vivid, saturated colors strongly over neutral gray/white regions
            let lumaWeight = (bri > 0.08 && bri < 0.94) ? 1.0 : 0.25
            let weight = (0.15 + sat * sat * 4.2) * lumaWeight

            let hBin = Int(hue * 12.0) % 12
            let bBin = min(Int(bri * 3.0), 3)
            let key = sat < 0.12 ? (100 + bBin) : (hBin * 4 + bBin)

            var bucket = buckets[key] ?? Bucket()
            bucket.rSum += r * weight
            bucket.gSum += g * weight
            bucket.bSum += b * weight
            bucket.weightSum += weight
            buckets[key] = bucket
        }

        let sorted = buckets.values
            .filter { $0.weightSum > 0 }
            .sorted { $0.weightSum > $1.weightSum }

        var chosen: [(r: Double, g: Double, b: Double)] = []
        for bucket in sorted {
            let r = bucket.rSum / bucket.weightSum
            let g = bucket.gSum / bucket.weightSum
            let b = bucket.bSum / bucket.weightSum
            let tooClose = chosen.contains { existing in
                let dr = existing.r - r
                let dg = existing.g - g
                let db = existing.b - b
                return (dr * dr + dg * dg + db * db) < 0.045
            }
            if !tooClose {
                chosen.append((r, g, b))
            }
            if chosen.count == 4 { break }
        }

        while chosen.count < 4 {
            if let first = chosen.first {
                let factor = 1.0 - Double(chosen.count) * 0.18
                chosen.append((first.r * factor, first.g * factor, first.b * factor))
            } else {
                return defaultPalette
            }
        }

        return chosen.map { rgb in
            let (h, s, br) = rgbToHSB(r: rgb.r, g: rgb.g, b: rgb.b)
            let tunedSat = min(max(s * 1.18, s > 0.06 ? 0.28 : 0.0), 0.92)
            let tunedBri = min(max(br * 0.72, 0.14), 0.56)
            return Color(hue: h, saturation: tunedSat, brightness: tunedBri)
        }
    }

    /// Generates a smooth 320px pre-blurred sRGB backdrop `CGImage` off the main thread
    /// matching `main`'s `.saturation(1.75).blur(radius: 68)` on 640px covers at ~0.4 MB
    /// instead of 80+ MB of Retina `.blur().drawingGroup()` Metal textures.
    nonisolated static func makeBlurredBackdropCGImage(from data: Data, radius: Double = 32.0, saturation: Double = 1.75) -> CGImage? {
        let span = PerfProbe.beginSpan("CoreImage.blurBackdrop", detail: "320px")
        defer { PerfProbe.endSpan(span, minMs: 4.0, isBackground: !Thread.isMainThread) }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 320,
              ] as CFDictionary)
        else {
            return nil
        }
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        // SwiftUI `.blur(radius: R)` ≈ Gaussian sigma R/2, so scale to ~0.21 * R at 320px
        // to preserve rich swirling album-art color waves ("переливания") instead of flat soup.
        let sigma = max(6.0, radius * 0.22 * (Double(max(thumb.width, thumb.height)) / 320.0))
        let ciImage = CIImage(cgImage: thumb)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: saturation])
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: sigma])
            .cropped(to: CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))
        return sharedCIContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: srgb)
    }

    nonisolated static func makeBlurredBackdropImage(from data: Data, radius: Double = 32.0, saturation: Double = 1.75) -> Image? {
        makeBlurredBackdropCGImage(from: data, radius: radius, saturation: saturation)
            .map { Image(decorative: $0, scale: 1.0) }
    }

    nonisolated static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

    private nonisolated static func rgbToHSB(r: Double, g: Double, b: Double) -> (hue: Double, sat: Double, bri: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let bri = maxC
        let sat = maxC > 0 ? (delta / maxC) : 0
        var hue = 0.0
        if delta > 0 {
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if maxC == g {
                hue = ((b - r) / delta) + 2.0
            } else {
                hue = ((r - g) / delta) + 4.0
            }
            hue /= 6.0
            if hue < 0 { hue += 1.0 }
        }
        return (hue, sat, bri)
    }

    /// Boosts a palette color into a vivid aurora lobe while preserving its hue so moving
    /// gradient waves contrast clearly against the deep dark backdrop.
    static func luminousVariant(of color: Color) -> Color {
        let nsColor = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(color)
        var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0, a: CGFloat = 1
        nsColor.getHue(&h, saturation: &s, brightness: &br, alpha: &a)
        let boostedSat = min(max(s * 1.35, s > 0.05 ? 0.42 : 0.0), 0.96)
        let boostedBri = min(max(br * 1.65, 0.52), 0.86)
        return Color(hue: Double(h), saturation: Double(boostedSat), brightness: Double(boostedBri))
    }

    enum HeartSurface {
        case bottomBar(isDark: Bool)
        case fullScreen
    }

    /// Picks a balanced, high-contrast favorite heart tint from an album cover palette so it
    /// harmonizes with the artwork without turning neon or disappearing on dark/light glass.
    /// Pure monochrome covers fall back cleanly to classic red (bottom bar) or white (fullscreen).
    static func heartColor(from palette: [Color], surface: HeartSurface) -> Color {
        let isDark: Bool
        let isFullScreen: Bool
        switch surface {
        case let .bottomBar(dark):
            isDark = dark
            isFullScreen = false
        case .fullScreen:
            isDark = true
            isFullScreen = true
        }
        let nsColors = palette.map { NSColor($0) }
        return Color(nsColor: heartNSColor(from: nsColors, isDark: isDark, isFullScreen: isFullScreen))
    }

    static func heartNSColor(from palette: [NSColor], isDark: Bool, isFullScreen: Bool = false) -> NSColor {
        let fallback: NSColor = isFullScreen ? .white : .systemRed
        // Take the actual dominant background color (`palette[0]`, falling back to `palette[1]`
        // only when slot 0 is transparent) rather than chasing the most saturated outlier pixel.
        guard let dominant = palette.first(where: { $0.alphaComponent > 0.05 })?.usingColorSpace(.sRGB) else {
            return fallback
        }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        dominant.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        // Monochrome dominant backgrounds keep the crisp classic fallback.
        guard s >= 0.10 else {
            return fallback
        }

        if isFullScreen {
            // Subtle halo tint for FullScreen (the heart glyph itself stays crisp pure white).
            let haloSat = min(max(s * 0.90, 0.30), 0.72)
            let haloBri = min(max(b * 1.65, 0.72), 0.92)
            return NSColor(hue: h, saturation: haloSat, brightness: haloBri, alpha: 1.0).usingColorSpace(.sRGB) ?? fallback
        }

        if isDark {
            // Lift dominant cover tone just enough to read cleanly on dark translucent glass
            // while staying faithful to the cover's real mood (no neon boost).
            let tunedSat = min(max(s * 0.95, 0.28), 0.72)
            let tunedBri = min(max(b * 1.65 + 0.12, 0.70), 0.90)
            return NSColor(hue: h, saturation: tunedSat, brightness: tunedBri, alpha: 1.0).usingColorSpace(.sRGB) ?? fallback
        } else {
            // Deepen dominant cover tone slightly for crisp contrast on light frosted glass.
            let tunedSat = min(max(s * 1.05, 0.36), 0.80)
            let tunedBri = min(max(b * 0.88, 0.30), 0.56)
            return NSColor(hue: h, saturation: tunedSat, brightness: tunedBri, alpha: 1.0).usingColorSpace(.sRGB) ?? fallback
        }
    }

    /// Loads an image (preferring SmartArtworkStore) and extracts its 4-color palette off the main thread.
    static func loadPalette(from url: URL?) async -> [Color] {
        guard let url else { return defaultPalette }
        if let data = await SmartArtworkStore.shared.fetchData(for: url) {
            return await Task.detached(priority: .utility) {
                extractPalette(from: data)
            }.value
        }
        return defaultPalette
    }
}

/// Continuous phase & energy integrator so play/pause transitions ease speed smoothly
/// without jumping wall-clock phase (`time * rate`) across hundreds of millions of radians.
@MainActor
final class BackdropPhaseClock {
    private let playRate: Double
    private let pauseRate: Double
    private var lastDate: Date?
    private var currentRate: Double
    private var accumulatedPhase: Double = 0
    private var smoothedEnergy: Double = 0

    init(playRate: Double = 0.58, pauseRate: Double = 0.14) {
        self.playRate = playRate
        self.pauseRate = pauseRate
        self.currentRate = pauseRate
    }

    func sample(at date: Date, isPlaying: Bool, rawEnergy: Double = 0) -> (phase: Double, energy: Double) {
        if let lastDate {
            let dt = min(max(date.timeIntervalSince(lastDate), 0), 0.1)
            let targetRate = isPlaying ? playRate : pauseRate
            currentRate += (targetRate - currentRate) * min(1.0, dt * 4.5)
            accumulatedPhase += dt * currentRate
            let targetEnergy = isPlaying ? rawEnergy : 0.0
            smoothedEnergy += (targetEnergy - smoothedEnergy) * min(1.0, dt * 7.0)
        }
        lastDate = date
        return (accumulatedPhase, smoothedEnergy)
    }
}

/// Smoothly interpolates 4-stop artwork palettes (plus luminous variants) and crossfades
/// blurred artwork images inside SwiftUI `Canvas` views, where `.animation` does not interpolate.
@MainActor
final class BackdropColorTransition {
    struct RGB {
        let r: Double
        let g: Double
        let b: Double

        var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0) }

        static func from(_ color: Color) -> RGB {
            let resolved = NSColor(color).usingColorSpace(.sRGB) ?? NSColor(red: 0.14, green: 0.15, blue: 0.20, alpha: 1.0)
            return RGB(
                r: Double(resolved.redComponent),
                g: Double(resolved.greenComponent),
                b: Double(resolved.blueComponent),
            )
        }

        static func lerp(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
            RGB(
                r: a.r + (b.r - a.r) * t,
                g: a.g + (b.g - a.g) * t,
                b: a.b + (b.b - a.b) * t,
            )
        }
    }

    struct Sample {
        let base: [Color]
        let luminous: [Color]
        let fromImage: Image?
        let toImage: Image?
        let progress: Double
    }

    private var fromBase: [RGB]
    private var toBase: [RGB]
    private var fromLuminous: [RGB]
    private var toLuminous: [RGB]
    private var fromImage: Image?
    private var toImage: Image?
    private var startDate: Date?
    private var duration: TimeInterval = 0.70

    init(palette: [Color], image: Image?) {
        let base = Self.extractRGB(from: palette, luminous: false)
        let lum = Self.extractRGB(from: palette, luminous: true)
        fromBase = base
        toBase = base
        fromLuminous = lum
        toLuminous = lum
        fromImage = image
        toImage = image
    }

    func snap(palette: [Color], image: Image?) {
        let base = Self.extractRGB(from: palette, luminous: false)
        let lum = Self.extractRGB(from: palette, luminous: true)
        fromBase = base
        toBase = base
        fromLuminous = lum
        toLuminous = lum
        fromImage = image
        toImage = image
        startDate = nil
    }

    func begin(toPalette palette: [Color], toImage image: Image?, duration: TimeInterval = 0.70, at now: Date = Date()) {
        let u = easedProgress(at: now)
        fromBase = (0 ..< 4).map { RGB.lerp(fromBase[$0], toBase[$0], u) }
        fromLuminous = (0 ..< 4).map { RGB.lerp(fromLuminous[$0], toLuminous[$0], u) }
        // Keep the latest fully targeted image as outgoing when skipping tracks rapidly.
        fromImage = toImage
        toBase = Self.extractRGB(from: palette, luminous: false)
        toLuminous = Self.extractRGB(from: palette, luminous: true)
        toImage = image
        self.duration = duration
        startDate = now
    }

    func sample(at now: Date) -> Sample {
        let u = easedProgress(at: now)
        if u >= 1.0, startDate != nil {
            fromBase = toBase
            fromLuminous = toLuminous
            fromImage = toImage
            startDate = nil
        }
        return Sample(
            base: (0 ..< 4).map { RGB.lerp(fromBase[$0], toBase[$0], u).color },
            luminous: (0 ..< 4).map { RGB.lerp(fromLuminous[$0], toLuminous[$0], u).color },
            fromImage: fromImage,
            toImage: toImage,
            progress: u,
        )
    }

    private func easedProgress(at now: Date) -> Double {
        guard let startDate else { return 1.0 }
        let raw = min(1.0, max(0.0, now.timeIntervalSince(startDate) / max(0.01, duration)))
        // Smoothstep ease-in-out for a calm color wash between tracks.
        return raw * raw * (3.0 - 2.0 * raw)
    }

    private static func extractRGB(from palette: [Color], luminous: Bool) -> [RGB] {
        (0 ..< 4).map { idx in
            let color = palette.indices.contains(idx) ? palette[idx] : ArtworkColorExtractor.defaultPalette[idx]
            return RGB.from(luminous ? ArtworkColorExtractor.luminousVariant(of: color) : color)
        }
    }
}

/// Remembers the last displayed detail header palette and caches extracted palettes by URL
/// so navigating from one artist/album to another transitions directly between their colors
/// without flashing a fallback color in between.
@Observable
@MainActor
final class DetailHeaderPaletteMemory {
    static let shared = DetailHeaderPaletteMemory()

    var activePalette: [Color] = ArtworkColorExtractor.defaultPalette
    private var cacheByURL: [String: [Color]] = [:]
    private var sectionPalettes: [NavigationItem: [Color]] = [:]

    static var activePalette: [Color] {
        get { shared.activePalette }
        set { shared.activePalette = newValue }
    }

    static func resolvePalette(for url: URL?) async -> [Color] {
        await shared.resolve(for: url)
    }

    static func resolvePalette(for images: ImageSet?, section: NavigationItem? = nil, scale: CGFloat = 2.0) async -> [Color] {
        await shared.resolve(for: images, section: section, scale: scale)
    }

    private static func orderedURLs(for images: ImageSet, scale: CGFloat) -> [URL] {
        let ordered = [
            images.url(for: 132, scale: scale),
            images.mediumURL,
        ].compactMap(\.self) + images.variants.map(\.url)

        var seenKeys = Set<String>()
        return ordered.filter { seenKeys.insert($0.absoluteString).inserted }
    }

    /// Synchronous in-memory lookup tracked by @Observable so returning to a warm section
    /// switches back to that entity's exact palette on frame 0.
    func cachedPalette(for images: ImageSet?, scale: CGFloat = 2.0) -> [Color]? {
        guard let images, !images.variants.isEmpty else { return nil }
        for url in Self.orderedURLs(for: images, scale: scale) {
            if let cached = cacheByURL[url.absoluteString] {
                return cached
            }
        }
        return nil
    }

    func cachedPalette(for url: URL?) -> [Color]? {
        guard let url else { return nil }
        return cacheByURL[url.absoluteString]
    }

    func sectionPalette(for section: NavigationItem?) -> [Color]? {
        guard let section else { return nil }
        return sectionPalettes[section]
    }

    func resolve(for images: ImageSet?, section: NavigationItem? = nil, scale: CGFloat = 2.0) async -> [Color] {
        guard let images, !images.variants.isEmpty else {
            return await resolve(for: nil, section: section)
        }

        // Check in-memory and URLCache across every size variant first so any previously
        // loaded thumbnail/cover resolves synchronously without triggering a new download.
        let uniqueURLs = Self.orderedURLs(for: images, scale: scale)

        for url in uniqueURLs {
            if let cached = cacheByURL[url.absoluteString] {
                if !Task.isCancelled {
                    if let section { sectionPalettes[section] = cached }
                    activePalette = cached
                }
                return cached
            }
        }

        for url in uniqueURLs {
            if Task.isCancelled { return activePalette }
            if let data = await SmartArtworkStore.shared.cachedData(for: url) {
                let extracted = await Task.detached(priority: .userInitiated) {
                    ArtworkColorExtractor.extractPalette(from: data)
                }.value
                cacheByURL[url.absoluteString] = extracted
                if !Task.isCancelled {
                    if let section { sectionPalettes[section] = extracted }
                    activePalette = extracted
                }
                return extracted
            }
        }

        for url in uniqueURLs {
            if Task.isCancelled { return activePalette }
            if let data = await SmartArtworkStore.shared.fetchData(for: url) {
                let extracted = await Task.detached(priority: .userInitiated) {
                    ArtworkColorExtractor.extractPalette(from: data)
                }.value
                cacheByURL[url.absoluteString] = extracted
                if !Task.isCancelled {
                    if let section { sectionPalettes[section] = extracted }
                    activePalette = extracted
                }
                return extracted
            }
        }

        return await resolve(for: nil, section: section)
    }

    func resolve(for url: URL?, section: NavigationItem? = nil) async -> [Color] {
        guard let url else {
            if !Task.isCancelled {
                if let section { sectionPalettes[section] = ArtworkColorExtractor.defaultPalette }
                activePalette = ArtworkColorExtractor.defaultPalette
            }
            return ArtworkColorExtractor.defaultPalette
        }
        let key = url.absoluteString
        if let cached = cacheByURL[key] {
            if !Task.isCancelled {
                if let section { sectionPalettes[section] = cached }
                activePalette = cached
            }
            return cached
        }
        let extracted = await ArtworkColorExtractor.loadPalette(from: url)
        cacheByURL[key] = extracted
        if !Task.isCancelled {
            if let section { sectionPalettes[section] = extracted }
            activePalette = extracted
        }
        return extracted
    }
}

/// Pure in-memory cache so opening FullScreenPlayerView or switching Startpage backdrop reads
/// previously resolved visuals synchronously without doing `URLCache` or image decoding in `body`.
@MainActor
enum CurrentTrackVisualCache {
    private static let maxEntries = 24
    private static var entries: [String: (image: Image, blurred: Image?, blurredCG: CGImage?, palette: [Color])] = [:]
    private static var insertionOrder: [String] = []
    private static var registeredTrim = false

    static func cachedVisual(for images: ImageSet?, scale: CGFloat) -> (image: Image, blurred: Image?, palette: [Color], key: String)? {
        registerTrimIfNeeded()
        guard let images else { return nil }
        let candidates = [
            images.url(for: 640, scale: scale),
            images.mediumURL,
            images.url(for: 300, scale: scale),
        ].compactMap(\.self)

        for url in candidates {
            let key = url.absoluteString
            if let hit = entries[key] {
                return (hit.image, hit.blurred, hit.palette, key)
            }
        }
        return nil
    }

    static func cachedBlurredCGImage(for key: String?) -> CGImage? {
        guard let key else { return nil }
        registerTrimIfNeeded()
        return entries[key]?.blurredCG
    }

    static func store(image: Image, blurred: Image? = nil, blurredCGImage: CGImage? = nil, palette: [Color], key: String) {
        registerTrimIfNeeded()
        if entries[key] == nil {
            insertionOrder.append(key)
            if insertionOrder.count > maxEntries {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        let existing = entries[key]
        entries[key] = (image, blurred ?? existing?.blurred, blurredCGImage ?? existing?.blurredCG, palette)
    }

    private static func registerTrimIfNeeded() {
        guard !registeredTrim else { return }
        registeredTrim = true
        SmartCacheManager.shared.registerMemoryTrimHandler {
            entries.removeAll()
            insertionOrder.removeAll()
        }
    }
}

// MARK: - GPU-Composited CoreAnimation Mesh Backdrop

/// Renders the drifting blurred-artwork + screen-blended radial orb mesh backdrop purely in
/// CoreAnimation layers so WindowServer composites motion on the GPU at ~0% CPU instead of
/// redrawing a full-screen SwiftUI `Canvas` every frame.
struct AppKitMeshBackdropRepresentable: NSViewRepresentable {
    enum Style {
        case fullScreen
        case inspector
    }

    let style: Style
    let palette: [Color]
    let artCGImage: CGImage?
    let artKey: String?
    let isMotionActive: Bool
    var snapGeneration: UInt64 = 0

    func makeNSView(context _: Context) -> AppKitMeshBackdropView {
        AppKitMeshBackdropView(style: style)
    }

    func updateNSView(_ view: AppKitMeshBackdropView, context _: Context) {
        view.configure(
            palette: palette,
            artCGImage: artCGImage,
            artKey: artKey,
            isMotionActive: isMotionActive,
            snapGeneration: snapGeneration,
        )
    }
}

final class AppKitMeshBackdropView: NSView {
    private struct OrbSpec {
        let paletteIndex: Int
        let diameterFactor: CGFloat
        let opacity: Double
        let baseX: CGFloat
        let ampX: CGFloat
        let freqX: Double
        let phaseX: Double
        let useCosX: Bool
        let baseY: CGFloat
        let ampY: CGFloat
        let freqY: Double
        let phaseY: Double
        let useCosY: Bool
    }

    private struct ArtLayerSpec {
        let opacity: Float
        let useScreenBlend: Bool
        let scale: CGFloat
        let ampX: CGFloat
        let freqX: Double
        let useCosX: Bool
        let ampY: CGFloat
        let freqY: Double
        let useCosY: Bool
        let degPerRad: Double
        let initialDeg: Double
    }

    private struct StyleConfig {
        let baseColor: CGColor
        let baseGradAlpha0: CGFloat
        let baseGradAlpha3: CGFloat
        let baseGradBlack: CGFloat
        let scrimColors: [CGColor]
        let scrimLocations: [NSNumber]
        let playRate: Double
        let crossfadeDuration: CFTimeInterval
        let orbs: [OrbSpec]
        let artLayers: [ArtLayerSpec]
    }

    private final class ArtSlot {
        let container = CALayer()
        let layers: [CALayer]
        var cgImage: CGImage?

        init(specs: [ArtLayerSpec]) {
            container.actions = AppKitMeshBackdropView.noActions
            container.opacity = 0
            container.masksToBounds = false
            let built: [CALayer] = specs.map { spec in
                let layer = CALayer()
                layer.actions = AppKitMeshBackdropView.noActions
                layer.opacity = spec.opacity
                layer.contentsGravity = .resizeAspectFill
                layer.magnificationFilter = .linear
                layer.minificationFilter = .linear
                if spec.useScreenBlend {
                    layer.compositingFilter = "screenBlendMode"
                }
                return layer
            }
            layers = built
            for layer in built {
                container.addSublayer(layer)
            }
        }
    }

    private static let noActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
        "contents": NSNull(),
        "colors": NSNull(),
        "locations": NSNull(),
        "startPoint": NSNull(),
        "endPoint": NSNull(),
        "hidden": NSNull(),
    ]

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        CGColor(colorSpace: srgbSpace, components: [r, g, b, a]) ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func config(for style: AppKitMeshBackdropRepresentable.Style) -> StyleConfig {
        switch style {
        case .fullScreen:
            StyleConfig(
                baseColor: srgb(0.03, 0.03, 0.05),
                baseGradAlpha0: 0.45,
                baseGradAlpha3: 0.35,
                baseGradBlack: 0.65,
                scrimColors: [srgb(0, 0, 0, 0.16), srgb(0, 0, 0, 0.22), srgb(0, 0, 0, 0.34)],
                scrimLocations: [0.0, 0.5, 1.0],
                playRate: 0.85,
                crossfadeDuration: 0.75,
                orbs: [
                    OrbSpec(paletteIndex: 0, diameterFactor: 1.38, opacity: 0.40, baseX: 0.24, ampX: 0.24, freqX: 0.78, phaseX: 0.0, useCosX: false, baseY: 0.34, ampY: 0.28, freqY: 0.62, phaseY: 0.0, useCosY: true),
                    OrbSpec(paletteIndex: 1, diameterFactor: 1.44, opacity: 0.44, baseX: 0.76, ampX: 0.22, freqX: 0.68, phaseX: 0.0, useCosX: true, baseY: 0.38, ampY: 0.30, freqY: 0.74, phaseY: 0.0, useCosY: false),
                    OrbSpec(paletteIndex: 2, diameterFactor: 1.32, opacity: 0.36, baseX: 0.50, ampX: 0.36, freqX: 0.56, phaseX: 1.4, useCosX: false, baseY: 0.72, ampY: 0.22, freqY: 0.70, phaseY: 0.0, useCosY: true),
                    OrbSpec(paletteIndex: 3, diameterFactor: 1.28, opacity: 0.32, baseX: 0.74, ampX: 0.20, freqX: 0.88, phaseX: 2.6, useCosX: false, baseY: 0.24, ampY: 0.28, freqY: 0.58, phaseY: 0.0, useCosY: true),
                ],
                artLayers: [
                    ArtLayerSpec(opacity: 0.64, useScreenBlend: false, scale: 1.58, ampX: 46, freqX: 0.55, useCosX: true, ampY: 34, freqY: 0.45, useCosY: false, degPerRad: 14.0, initialDeg: 0.0),
                    ArtLayerSpec(opacity: 0.40, useScreenBlend: true, scale: 1.48, ampX: 42, freqX: 0.42, useCosX: false, ampY: 32, freqY: 0.50, useCosY: true, degPerRad: -11.0, initialDeg: 125.0),
                ],
            )
        case .inspector:
            StyleConfig(
                baseColor: srgb(0.04, 0.04, 0.06),
                baseGradAlpha0: 0.42,
                baseGradAlpha3: 0.35,
                baseGradBlack: 0.55,
                scrimColors: [srgb(0, 0, 0, 0.14), srgb(0, 0, 0, 0.32)],
                scrimLocations: [0.0, 1.0],
                playRate: 0.85,
                crossfadeDuration: 0.70,
                orbs: [
                    OrbSpec(paletteIndex: 1, diameterFactor: 1.24, opacity: 0.68, baseX: 0.28, ampX: 0.34, freqX: 0.80, phaseX: 0.0, useCosX: false, baseY: 0.26, ampY: 0.26, freqY: 0.64, phaseY: 0.0, useCosY: true),
                    OrbSpec(paletteIndex: 2, diameterFactor: 1.32, opacity: 0.66, baseX: 0.72, ampX: 0.30, freqX: 0.68, phaseX: 0.0, useCosX: true, baseY: 0.68, ampY: 0.26, freqY: 0.74, phaseY: 0.0, useCosY: false),
                    OrbSpec(paletteIndex: 0, diameterFactor: 1.16, opacity: 0.60, baseX: 0.50, ampX: 0.36, freqX: 0.58, phaseX: 1.4, useCosX: false, baseY: 0.48, ampY: 0.32, freqY: 0.66, phaseY: 0.0, useCosY: true),
                    OrbSpec(paletteIndex: 3, diameterFactor: 1.08, opacity: 0.56, baseX: 0.65, ampX: 0.28, freqX: 0.86, phaseX: 2.1, useCosX: true, baseY: 0.22, ampY: 0.24, freqY: 0.58, phaseY: 0.0, useCosY: false),
                ],
                artLayers: [
                    ArtLayerSpec(opacity: 0.38, useScreenBlend: true, scale: 1.52, ampX: 20, freqX: 0.55, useCosX: true, ampY: 20, freqY: 0.46, useCosY: false, degPerRad: 14.0, initialDeg: 0.0),
                ],
            )
        }
    }

    private let style: AppKitMeshBackdropRepresentable.Style
    private let cfg: StyleConfig
    private let baseGradientLayer = CAGradientLayer()
    private let artSlots: [ArtSlot]
    private let orbLayers: [CAGradientLayer]
    private let scrimLayer = CAGradientLayer()

    private var activeSlotIndex = 0
    private var hasConfiguredOnce = false
    private var lastSnapGeneration: UInt64 = 0
    private var lastSignature = ""
    private var lastArtKey: String?
    private var lastHasArtImage = false
    private var lastBoundsSize: CGSize = .zero
    private var lastPaletteCG: [CGColor] = []
    private var lastLuminousCG: [CGColor] = []

    private var isMotionRunning = false
    private var accumulatedMotionSeconds: CFTimeInterval = 0
    private var motionResumedAt: CFTimeInterval?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    init(style: AppKitMeshBackdropRepresentable.Style) {
        self.style = style
        self.cfg = Self.config(for: style)
        self.artSlots = [ArtSlot(specs: cfg.artLayers), ArtSlot(specs: cfg.artLayers)]
        self.orbLayers = cfg.orbs.map { _ in
            let orb = CAGradientLayer()
            orb.type = .radial
            orb.startPoint = CGPoint(x: 0.5, y: 0.5)
            orb.endPoint = CGPoint(x: 1.0, y: 1.0)
            orb.locations = [0.0, 0.48, 1.0]
            orb.compositingFilter = "screenBlendMode"
            orb.actions = Self.noActions
            return orb
        }
        super.init(frame: .zero)
        wantsLayer = true
        guard let root = layer else { return }
        root.actions = Self.noActions
        root.isOpaque = true
        root.masksToBounds = true
        root.backgroundColor = cfg.baseColor

        baseGradientLayer.actions = Self.noActions
        baseGradientLayer.startPoint = CGPoint(x: 0, y: 0)
        baseGradientLayer.endPoint = CGPoint(x: 1, y: 1)
        baseGradientLayer.locations = [0.0, 0.5, 1.0]
        root.addSublayer(baseGradientLayer)

        for slot in artSlots {
            root.addSublayer(slot.container)
        }
        for orb in orbLayers {
            root.addSublayer(orb)
        }

        scrimLayer.actions = Self.noActions
        scrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
        scrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
        scrimLayer.colors = cfg.scrimColors
        scrimLayer.locations = cfg.scrimLocations
        root.addSublayer(scrimLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5, size != lastBoundsSize else { return }
        lastBoundsSize = size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutAllLayers(for: size)
        CATransaction.commit()
        if isMotionRunning {
            installMotionAnimations(atElapsed: currentMotionSeconds())
        } else {
            applyStaticPositions(atElapsed: accumulatedMotionSeconds)
        }
    }

    func configure(
        palette: [Color],
        artCGImage: CGImage?,
        artKey: String?,
        isMotionActive: Bool,
        snapGeneration: UInt64,
    ) {
        let baseColors = (0 ..< 4).map { idx -> CGColor in
            let c = palette.indices.contains(idx) ? palette[idx] : ArtworkColorExtractor.defaultPalette[idx]
            let ns = NSColor(c).usingColorSpace(.sRGB) ?? NSColor(red: 0.14, green: 0.15, blue: 0.20, alpha: 1.0)
            return Self.srgb(ns.redComponent, ns.greenComponent, ns.blueComponent, 1.0)
        }
        let luminousColors = (0 ..< 4).map { idx -> CGColor in
            let c = palette.indices.contains(idx) ? palette[idx] : ArtworkColorExtractor.defaultPalette[idx]
            let lum = ArtworkColorExtractor.luminousVariant(of: c)
            let ns = NSColor(lum).usingColorSpace(.sRGB) ?? NSColor(red: 0.30, green: 0.32, blue: 0.42, alpha: 1.0)
            return Self.srgb(ns.redComponent, ns.greenComponent, ns.blueComponent, 1.0)
        }

        let signature = Self.makeSignature(baseColors: baseColors, artKey: artKey, hasImage: artCGImage != nil)
        let shouldSnap = !hasConfiguredOnce || snapGeneration != lastSnapGeneration

        if shouldSnap {
            hasConfiguredOnce = true
            lastSnapGeneration = snapGeneration
            lastSignature = signature
            lastArtKey = artKey
            lastHasArtImage = (artCGImage != nil)
            lastPaletteCG = baseColors
            lastLuminousCG = luminousColors
            applyVisuals(base: baseColors, luminous: luminousColors, artCG: artCGImage, animate: false)
        } else if signature != lastSignature {
            // Avoid crossfading to an empty dark frame while a real artwork URL is still decoding.
            let droppingArtDuringDecode = (artCGImage == nil && artKey != nil && lastHasArtImage)
            if !droppingArtDuringDecode {
                let imageChanged = (artKey != lastArtKey || (artCGImage != nil) != lastHasArtImage)
                lastSignature = signature
                lastArtKey = artKey
                lastHasArtImage = (artCGImage != nil)
                lastPaletteCG = baseColors
                lastLuminousCG = luminousColors
                applyVisuals(
                    base: baseColors,
                    luminous: luminousColors,
                    artCG: artCGImage,
                    animate: true,
                    crossfadeArt: imageChanged,
                )
            }
        }

        setMotionRunning(isMotionActive)
    }

    private static func makeSignature(baseColors: [CGColor], artKey: String?, hasImage: Bool) -> String {
        var hasher = Hasher()
        for cg in baseColors {
            if let comps = cg.components, comps.count >= 3 {
                hasher.combine(Int((comps[0] * 255).rounded()))
                hasher.combine(Int((comps[1] * 255).rounded()))
                hasher.combine(Int((comps[2] * 255).rounded()))
            }
        }
        return "\(artKey ?? "")|\(hasImage ? 1 : 0)|\(hasher.finalize())"
    }

    private func applyVisuals(
        base: [CGColor],
        luminous: [CGColor],
        artCG: CGImage?,
        animate: Bool,
        crossfadeArt: Bool = true,
    ) {
        let baseGradColors: [CGColor] = [
            withAlpha(base[0], cfg.baseGradAlpha0),
            withAlpha(base[3], cfg.baseGradAlpha3),
            Self.srgb(0, 0, 0, cfg.baseGradBlack),
        ]

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if animate {
            animateColors(on: baseGradientLayer, to: baseGradColors, key: "baseColors")
        } else {
            baseGradientLayer.removeAnimation(forKey: "baseColors")
            baseGradientLayer.colors = baseGradColors
        }

        for (idx, orb) in orbLayers.enumerated() {
            let spec = cfg.orbs[idx]
            let color = luminous[spec.paletteIndex]
            let op = CGFloat(min(0.95, spec.opacity))
            let newColors: [CGColor] = [
                withAlpha(color, op),
                withAlpha(color, op * 0.38),
                withAlpha(color, 0.0),
            ]
            if animate {
                animateColors(on: orb, to: newColors, key: "orbColors")
            } else {
                orb.removeAnimation(forKey: "orbColors")
                orb.colors = newColors
            }
        }

        if !animate {
            let active = artSlots[activeSlotIndex]
            let inactive = artSlots[1 - activeSlotIndex]
            inactive.container.removeAnimation(forKey: "fade")
            inactive.container.opacity = 0
            inactive.cgImage = nil
            for layer in inactive.layers { layer.contents = nil }

            active.container.removeAnimation(forKey: "fade")
            active.cgImage = artCG
            for layer in active.layers { layer.contents = artCG }
            active.container.opacity = artCG != nil ? 1.0 : 0.0
            layoutArtSlot(active, for: bounds.size)
        } else if crossfadeArt {
            let oldSlot = artSlots[activeSlotIndex]
            let newSlotIndex = 1 - activeSlotIndex
            let newSlot = artSlots[newSlotIndex]
            activeSlotIndex = newSlotIndex

            newSlot.cgImage = artCG
            for layer in newSlot.layers { layer.contents = artCG }
            layoutArtSlot(newSlot, for: bounds.size)

            animateOpacity(on: oldSlot.container, to: 0.0)
            animateOpacity(on: newSlot.container, to: artCG != nil ? 1.0 : 0.0)
        }

        CATransaction.commit()
    }

    private func animateColors(on layer: CAGradientLayer, to newColors: [CGColor], key: String) {
        let fromColors = (layer.presentation()?.colors as? [CGColor]) ?? (layer.colors as? [CGColor]) ?? newColors
        layer.colors = newColors
        let anim = CABasicAnimation(keyPath: "colors")
        anim.fromValue = fromColors
        anim.toValue = newColors
        anim.duration = cfg.crossfadeDuration
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: key)
    }

    private func animateOpacity(on layer: CALayer, to target: Float) {
        let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
        layer.opacity = target
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = fromOpacity
        anim.toValue = target
        anim.duration = cfg.crossfadeDuration
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(anim, forKey: "fade")
    }

    private func withAlpha(_ color: CGColor, _ alpha: CGFloat) -> CGColor {
        color.copy(alpha: alpha) ?? color
    }

    private func layoutAllLayers(for size: CGSize) {
        let fullFrame = CGRect(origin: .zero, size: size)
        baseGradientLayer.frame = fullFrame
        scrimLayer.frame = fullFrame
        for slot in artSlots {
            slot.container.frame = fullFrame
            layoutArtSlot(slot, for: size)
        }
        let minDim = min(size.width, size.height)
        for (idx, orb) in orbLayers.enumerated() {
            let d = minDim * cfg.orbs[idx].diameterFactor
            orb.bounds = CGRect(x: 0, y: 0, width: d, height: d)
        }
    }

    private func layoutArtSlot(_ slot: ArtSlot, for size: CGSize) {
        guard size.width > 0.5, size.height > 0.5 else { return }
        let srcW = CGFloat(max(slot.cgImage?.width ?? 320, 1))
        let srcH = CGFloat(max(slot.cgImage?.height ?? 320, 1))
        let fillScale = max(size.width / srcW, size.height / srcH)
        let baseW = srcW * fillScale
        let baseH = srcH * fillScale
        for (idx, layer) in slot.layers.enumerated() {
            let spec = cfg.artLayers[idx]
            layer.bounds = CGRect(x: 0, y: 0, width: baseW * spec.scale, height: baseH * spec.scale)
        }
    }

    private func currentMotionSeconds() -> CFTimeInterval {
        guard let resumed = motionResumedAt else { return accumulatedMotionSeconds }
        return accumulatedMotionSeconds + max(0, CACurrentMediaTime() - resumed)
    }

    private func setMotionRunning(_ running: Bool) {
        guard running != isMotionRunning else { return }
        if running {
            isMotionRunning = true
            motionResumedAt = CACurrentMediaTime()
            installMotionAnimations(atElapsed: accumulatedMotionSeconds)
        } else {
            accumulatedMotionSeconds = currentMotionSeconds()
            motionResumedAt = nil
            isMotionRunning = false
            removeMotionAnimations()
            applyStaticPositions(atElapsed: accumulatedMotionSeconds)
        }
    }

    private func applyStaticPositions(atElapsed elapsed: CFTimeInterval) {
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        let t = elapsed * cfg.playRate

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (idx, orb) in orbLayers.enumerated() {
            let spec = cfg.orbs[idx]
            let xWave = spec.useCosX ? cos(t * spec.freqX + spec.phaseX) : sin(t * spec.freqX + spec.phaseX)
            let yWave = spec.useCosY ? cos(t * spec.freqY + spec.phaseY) : sin(t * spec.freqY + spec.phaseY)
            orb.position = CGPoint(
                x: size.width * (spec.baseX + spec.ampX * CGFloat(xWave)),
                y: size.height * (spec.baseY + spec.ampY * CGFloat(yWave)),
            )
        }

        for slot in artSlots {
            for (idx, layer) in slot.layers.enumerated() {
                let spec = cfg.artLayers[idx]
                let xWave = spec.useCosX ? cos(t * spec.freqX) : sin(t * spec.freqX)
                let yWave = spec.useCosY ? cos(t * spec.freqY) : sin(t * spec.freqY)
                layer.position = CGPoint(
                    x: size.width * 0.5 + spec.ampX * CGFloat(xWave),
                    y: size.height * 0.5 + spec.ampY * CGFloat(yWave),
                )
                let radians = (t * spec.degPerRad + spec.initialDeg) * (.pi / 180.0)
                layer.transform = CATransform3DMakeRotation(CGFloat(radians), 0, 0, 1)
            }
        }

        CATransaction.commit()
    }

    private func installMotionAnimations(atElapsed elapsed: CFTimeInterval) {
        let size = bounds.size
        guard size.width > 0.5, size.height > 0.5 else { return }
        let rate = cfg.playRate

        for (idx, orb) in orbLayers.enumerated() {
            let spec = cfg.orbs[idx]
            orb.add(
                Self.waveAnimation(
                    keyPath: "position.x",
                    center: size.width * spec.baseX,
                    amplitude: size.width * spec.ampX,
                    freq: spec.freqX * rate,
                    phase: spec.phaseX,
                    useCos: spec.useCosX,
                    elapsed: elapsed,
                ),
                forKey: "mx",
            )
            orb.add(
                Self.waveAnimation(
                    keyPath: "position.y",
                    center: size.height * spec.baseY,
                    amplitude: size.height * spec.ampY,
                    freq: spec.freqY * rate,
                    phase: spec.phaseY,
                    useCos: spec.useCosY,
                    elapsed: elapsed,
                ),
                forKey: "my",
            )
        }

        for slot in artSlots {
            for (idx, layer) in slot.layers.enumerated() {
                let spec = cfg.artLayers[idx]
                layer.add(
                    Self.waveAnimation(
                        keyPath: "position.x",
                        center: size.width * 0.5,
                        amplitude: spec.ampX,
                        freq: spec.freqX * rate,
                        phase: 0,
                        useCos: spec.useCosX,
                        elapsed: elapsed,
                    ),
                    forKey: "mx",
                )
                layer.add(
                    Self.waveAnimation(
                        keyPath: "position.y",
                        center: size.height * 0.5,
                        amplitude: spec.ampY,
                        freq: spec.freqY * rate,
                        phase: 0,
                        useCos: spec.useCosY,
                        elapsed: elapsed,
                    ),
                    forKey: "my",
                )
                let omega = rate * spec.degPerRad * (.pi / 180.0)
                let rotDuration = (2.0 * .pi) / max(abs(omega), 0.001)
                let startRad = spec.initialDeg * (.pi / 180.0)
                let rot = CABasicAnimation(keyPath: "transform.rotation.z")
                rot.fromValue = startRad
                rot.toValue = startRad + (omega >= 0 ? 2.0 * .pi : -2.0 * .pi)
                rot.duration = rotDuration
                rot.repeatCount = .infinity
                rot.timeOffset = elapsed.truncatingRemainder(dividingBy: rotDuration)
                rot.isRemovedOnCompletion = false
                layer.add(rot, forKey: "mr")
            }
        }
    }

    private func removeMotionAnimations() {
        for orb in orbLayers {
            orb.removeAnimation(forKey: "mx")
            orb.removeAnimation(forKey: "my")
        }
        for slot in artSlots {
            for layer in slot.layers {
                layer.removeAnimation(forKey: "mx")
                layer.removeAnimation(forKey: "my")
                layer.removeAnimation(forKey: "mr")
            }
        }
    }

    private static func waveAnimation(
        keyPath: String,
        center: CGFloat,
        amplitude: CGFloat,
        freq: Double,
        phase: Double,
        useCos: Bool,
        elapsed: CFTimeInterval,
    ) -> CAKeyframeAnimation {
        let period = (2.0 * .pi) / max(freq, 0.001)
        let steps = 32
        var values: [CGFloat] = []
        values.reserveCapacity(steps + 1)
        for i in 0 ... steps {
            let theta = (2.0 * .pi * Double(i) / Double(steps)) + phase
            let wave = useCos ? cos(theta) : sin(theta)
            values.append(center + amplitude * CGFloat(wave))
        }
        let anim = CAKeyframeAnimation(keyPath: keyPath)
        anim.values = values
        anim.duration = period
        anim.calculationMode = .linear
        anim.repeatCount = .infinity
        anim.timeOffset = elapsed.truncatingRemainder(dividingBy: period)
        anim.isRemovedOnCompletion = false
        return anim
    }
}
