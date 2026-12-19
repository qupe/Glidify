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

    /// Generates a smooth 320px pre-blurred sRGB backdrop bitmap off the main thread
    /// matching `main`'s `.saturation(1.75).blur(radius: 68)` on 640px covers at ~0.4 MB
    /// instead of 80+ MB of Retina `.blur().drawingGroup()` Metal textures.
    nonisolated static func makeBlurredBackdropImage(from data: Data, radius: Double = 32.0, saturation: Double = 1.75) -> Image? {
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
        guard let blurred = sharedCIContext.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: srgb) else {
            return nil
        }
        return Image(decorative: blurred, scale: 1.0)
    }

    private nonisolated static let sharedCIContext = CIContext(options: [.cacheIntermediates: false])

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

    /// Loads an image (preferring URLCache) and extracts its 4-color palette off the main thread.
    static func loadPalette(from url: URL?) async -> [Color] {
        guard let url else { return defaultPalette }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        let cachedPalette: [Color]? = await Task.detached(priority: .utility) {
            guard let cached = URLCache.shared.cachedResponse(for: request) else { return nil }
            return extractPalette(from: cached.data)
        }.value
        if let cachedPalette {
            return cachedPalette
        }
        if let (data, response) = try? await URLSession.shared.data(for: request) {
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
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

        let urlCachedResult: (key: String, palette: [Color])? = await Task.detached(priority: .userInitiated) {
            for url in uniqueURLs {
                if Task.isCancelled { return nil }
                let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
                if let cached = URLCache.shared.cachedResponse(for: request) {
                    let extracted = ArtworkColorExtractor.extractPalette(from: cached.data)
                    return (url.absoluteString, extracted)
                }
            }
            return nil
        }.value
        if let urlCachedResult {
            cacheByURL[urlCachedResult.key] = urlCachedResult.palette
            if !Task.isCancelled {
                if let section { sectionPalettes[section] = urlCachedResult.palette }
                activePalette = urlCachedResult.palette
            }
            return urlCachedResult.palette
        }

        for url in uniqueURLs {
            if Task.isCancelled { return activePalette }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
            if let (data, response) = try? await URLSession.shared.data(for: request) {
                URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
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
    private static var entries: [String: (image: Image, blurred: Image?, palette: [Color])] = [:]
    private static var insertionOrder: [String] = []

    static func cachedVisual(for images: ImageSet?, scale: CGFloat) -> (image: Image, blurred: Image?, palette: [Color], key: String)? {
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

    static func store(image: Image, blurred: Image? = nil, palette: [Color], key: String) {
        if entries[key] == nil {
            insertionOrder.append(key)
            if insertionOrder.count > maxEntries {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[key] = (image, blurred ?? entries[key]?.blurred, palette)
    }
}
