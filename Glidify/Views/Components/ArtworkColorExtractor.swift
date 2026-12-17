//
//  ArtworkColorExtractor.swift
//  Spotifly
//
//  Extracts a rich multi-color palette from album artwork for MeshGradient backgrounds
//

import AppKit
import SwiftUI

enum ArtworkColorExtractor {
    static let defaultPalette: [Color] = [
        Color(red: 0.12, green: 0.12, blue: 0.14),
        Color(red: 0.16, green: 0.16, blue: 0.18),
        Color(red: 0.10, green: 0.10, blue: 0.12),
        Color(red: 0.08, green: 0.08, blue: 0.10),
    ]

    /// Extracts 4 visually distinct dominant colors from an NSImage for animated mesh backdrops.
    static func extractPalette(from image: NSImage) -> [Color] {
        let sampleSize = 24
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: sampleSize,
            pixelsHigh: sampleSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0,
        ) else {
            return defaultPalette
        }

        NSGraphicsContext.saveGraphicsState()
        let ctx = NSGraphicsContext(bitmapImageRep: rep)
        ctx?.imageInterpolation = .medium
        NSGraphicsContext.current = ctx
        image.draw(
            in: NSRect(x: 0, y: 0, width: sampleSize, height: sampleSize),
            from: .zero,
            operation: .copy,
            fraction: 1.0,
        )
        NSGraphicsContext.restoreGraphicsState()

        struct Bucket {
            var rSum: Double = 0
            var gSum: Double = 0
            var bSum: Double = 0
            var weightSum: Double = 0
        }

        // Quantize hue+brightness into buckets so distinct regions survive instead of averaging to grey
        var buckets: [Int: Bucket] = [:]
        for y in 0 ..< sampleSize {
            for x in 0 ..< sampleSize {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let r = Double(c.redComponent)
                let g = Double(c.greenComponent)
                let b = Double(c.blueComponent)
                let a = Double(c.alphaComponent)
                guard a > 0.5 else { continue }

                var hue: CGFloat = 0
                var sat: CGFloat = 0
                var bri: CGFloat = 0
                c.getHue(&hue, saturation: &sat, brightness: &bri, alpha: nil)

                // Prioritize vivid, saturated colors strongly over neutral gray/white regions
                let lumaWeight = (bri > 0.08 && bri < 0.94) ? 1.0 : 0.25
                let satD = Double(sat)
                let weight = (0.15 + satD * satD * 4.2) * lumaWeight

                let hBin = Int(hue * 12) % 12
                let bBin = Int(bri * 3)
                let key = sat < 0.12 ? (100 + bBin) : (hBin * 4 + bBin)

                var bucket = buckets[key] ?? Bucket()
                bucket.rSum += r * weight
                bucket.gSum += g * weight
                bucket.bSum += b * weight
                bucket.weightSum += weight
                buckets[key] = bucket
            }
        }

        let sorted = buckets.values
            .filter { $0.weightSum > 0 }
            .sorted { $0.weightSum > $1.weightSum }

        var chosen: [(r: Double, g: Double, b: Double)] = []
        for bucket in sorted {
            let r = bucket.rSum / bucket.weightSum
            let g = bucket.gSum / bucket.weightSum
            let b = bucket.bSum / bucket.weightSum
            // Keep colors reasonably distinct in RGB space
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
            // Slightly deepen & enrich colors so white text/lyrics always pop cleanly
            let nsColor = NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
            var h: CGFloat = 0, s: CGFloat = 0, br: CGFloat = 0
            nsColor.getHue(&h, saturation: &s, brightness: &br, alpha: nil)
            let tunedSat = min(max(s * 1.18, s > 0.06 ? 0.28 : 0.0), 0.92)
            let tunedBri = min(max(br * 0.72, 0.14), 0.56)
            return Color(hue: Double(h), saturation: Double(tunedSat), brightness: Double(tunedBri))
        }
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

    /// Loads an image (preferring URLCache) and extracts its 4-color palette.
    static func loadPalette(from url: URL?) async -> [Color] {
        guard let url else { return defaultPalette }
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        if let cached = URLCache.shared.cachedResponse(for: request),
           let nsImage = NSImage(data: cached.data)
        {
            return extractPalette(from: nsImage)
        }
        if let (data, response) = try? await URLSession.shared.data(for: request),
           let nsImage = NSImage(data: data)
        {
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            return extractPalette(from: nsImage)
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

/// Remembers the last displayed detail header palette and caches extracted palettes by URL
/// so navigating from one artist/album to another transitions directly between their colors
/// without flashing a fallback color in between.
@Observable
@MainActor
final class DetailHeaderPaletteMemory {
    static let shared = DetailHeaderPaletteMemory()

    var activePalette: [Color] = ArtworkColorExtractor.defaultPalette
    private var cacheByURL: [String: [Color]] = [:]

    static var activePalette: [Color] {
        get { shared.activePalette }
        set { shared.activePalette = newValue }
    }

    static func resolvePalette(for url: URL?) async -> [Color] {
        await shared.resolve(for: url)
    }

    static func resolvePalette(for images: ImageSet?, scale: CGFloat = 2.0) async -> [Color] {
        await shared.resolve(for: images, scale: scale)
    }

    func resolve(for images: ImageSet?, scale: CGFloat = 2.0) async -> [Color] {
        guard let images, !images.variants.isEmpty else {
            return await resolve(for: nil)
        }

        // Check in-memory and URLCache across every size variant first so any previously
        // loaded thumbnail/cover resolves synchronously without triggering a new download.
        let orderedURLs = [
            images.url(for: 132, scale: scale),
            images.mediumURL,
        ].compactMap(\.self) + images.variants.map(\.url)

        var seenKeys = Set<String>()
        let uniqueURLs = orderedURLs.filter { seenKeys.insert($0.absoluteString).inserted }

        for url in uniqueURLs {
            if let cached = cacheByURL[url.absoluteString] {
                activePalette = cached
                return cached
            }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
            if let cached = URLCache.shared.cachedResponse(for: request),
               let nsImage = NSImage(data: cached.data)
            {
                let extracted = ArtworkColorExtractor.extractPalette(from: nsImage)
                cacheByURL[url.absoluteString] = extracted
                activePalette = extracted
                return extracted
            }
        }

        for url in uniqueURLs {
            if Task.isCancelled { return activePalette }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
            if let (data, response) = try? await URLSession.shared.data(for: request),
               let nsImage = NSImage(data: data)
            {
                URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
                let extracted = ArtworkColorExtractor.extractPalette(from: nsImage)
                cacheByURL[url.absoluteString] = extracted
                activePalette = extracted
                return extracted
            }
        }

        return await resolve(for: nil)
    }

    func resolve(for url: URL?) async -> [Color] {
        guard let url else {
            activePalette = ArtworkColorExtractor.defaultPalette
            return ArtworkColorExtractor.defaultPalette
        }
        let key = url.absoluteString
        if let cached = cacheByURL[key] {
            activePalette = cached
            return cached
        }
        let extracted = await ArtworkColorExtractor.loadPalette(from: url)
        cacheByURL[key] = extracted
        activePalette = extracted
        return extracted
    }
}

/// Synchronous URLCache/memory lookup so opening FullScreenPlayerView has the track's
/// real cover & color palette on Frame 0 instead of flashing a placeholder backdrop.
@MainActor
enum CurrentTrackVisualCache {
    private static var lastKey: String?
    private static var lastImage: Image?
    private static var lastPalette: [Color]?

    static func cachedVisual(for images: ImageSet?, scale: CGFloat) -> (image: Image, palette: [Color], key: String)? {
        guard let images else { return nil }
        let candidates = [
            images.url(for: 640, scale: scale),
            images.mediumURL,
            images.url(for: 300, scale: scale),
        ].compactMap(\.self)

        for url in candidates {
            let key = url.absoluteString
            if lastKey == key, let lastImage, let lastPalette {
                return (lastImage, lastPalette, key)
            }
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
            if let cached = URLCache.shared.cachedResponse(for: request),
               let nsImage = NSImage(data: cached.data)
            {
                let img = Image(nsImage: nsImage)
                let pal = ArtworkColorExtractor.extractPalette(from: nsImage)
                store(image: img, palette: pal, key: key)
                return (img, pal, key)
            }
        }
        return nil
    }

    static func store(image: Image, palette: [Color], key: String) {
        lastKey = key
        lastImage = image
        lastPalette = palette
    }
}
