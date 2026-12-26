//
//  RetryingAsyncImage.swift
//  Spotifly
//
//  A cached, off-main-thread image loader that retries when the network returns.
//

import AppKit
import ImageIO
import SwiftUI

/// Single process-wide decoded `CGImage` RAM cache shared by both SwiftUI `RetryingAsyncImage`
/// and AppKit `AppKitArtworkCache` so identical covers are never decoded or retained twice.
@MainActor
enum SharedDecodedArtworkCache {
    /// Dedicated bucket for small table/sidebar thumbnails (`<= 128px`) so large 360–640px
    /// covers in Inspector/FullScreen/Albums never evict list thumbnails and cause blinking.
    private static let thumbCache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 600
        c.totalCostLimit = 12 * 1_048_576
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()

    private static let cache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 200
        c.totalCostLimit = 36 * 1_048_576
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()

    private static func bucket(for maxPixelSize: Int) -> NSCache<NSString, CGImage> {
        maxPixelSize <= 128 ? thumbCache : cache
    }

    static func cacheKey(url: URL, maxPixelSize: Int) -> NSString {
        "\(url.absoluteString)#\(maxPixelSize)" as NSString
    }

    static func cgImage(for url: URL, maxPixelSize: Int) -> CGImage? {
        bucket(for: maxPixelSize).object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize))
    }

    static func image(for url: URL, maxPixelSize: Int) -> Image? {
        guard let cg = cgImage(for: url, maxPixelSize: maxPixelSize) else { return nil }
        return Image(decorative: cg, scale: 1.0)
    }

    static func nsImage(for url: URL, maxPixelSize: Int) -> NSImage? {
        guard let cg = cgImage(for: url, maxPixelSize: maxPixelSize) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func store(_ cgImage: CGImage, for url: URL, maxPixelSize: Int) {
        let cost = max(1024, cgImage.width * cgImage.height * 4)
        bucket(for: maxPixelSize).setObject(cgImage, forKey: cacheKey(url: url, maxPixelSize: maxPixelSize), cost: cost)
    }

    static func removeAll() {
        thumbCache.removeAllObjects()
        cache.removeAllObjects()
    }
}

/// Eagerly decodes and downsamples images off the main thread via ImageIO so Core Animation
/// never stalls the main thread decompressing full 640px JPEGs during scrolling or tab switches.
nonisolated func decodeThumbnailCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
    let span = PerfProbe.beginSpan("ImageIO.decodeThumb", detail: "\(maxPixelSize)px")
    defer { PerfProbe.endSpan(span, minMs: 4.0, isBackground: !Thread.isMainThread) }
    let options: [CFString: Any] = [
        kCGImageSourceShouldCache: false,
    ]
    guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
        return nil
    }
    let thumbOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
}

nonisolated func decodeThumbnailImage(from data: Data, maxPixelSize: Int) -> Image? {
    guard let cgImage = decodeThumbnailCGImage(from: data, maxPixelSize: maxPixelSize) else {
        return nil
    }
    return Image(decorative: cgImage, scale: 1.0)
}

/// Decodes and caches images off the main thread so fast trackpad scrolling in `LazyVStack`
/// renders previously loaded tiles synchronously with zero `AsyncImage` hitching.
struct RetryingAsyncImage<Content: View>: View {
    let url: URL
    var targetPixelSize: Int = 360
    @ViewBuilder let content: (AsyncImagePhase) -> Content

    static var retryPauses: [Duration] {
        [.seconds(5), .seconds(30), .seconds(180)]
    }

    private enum Status {
        case loading, loaded, failed
    }

    @State private var loadedKey: String?
    @State private var loadedImage: Image?
    @State private var failedError: Error?
    @State private var attempt = 0
    @State private var status = Status.loading
    @State private var retries = 0

    private var currentKey: String {
        "\(url.absoluteString)#\(targetPixelSize)"
    }

    private var resolvedImage: Image? {
        if loadedKey == currentKey, let loadedImage {
            return loadedImage
        }
        return SharedDecodedArtworkCache.image(for: url, maxPixelSize: targetPixelSize)
    }

    var body: some View {
        Group {
            if let instant = resolvedImage {
                content(.success(instant))
            } else {
                let phase: AsyncImagePhase = if let failedError {
                    .failure(failedError)
                } else {
                    .empty
                }
                content(phase)
                    .task(id: "\(currentKey)-\(attempt)") {
                        await fetchAndDecode(for: url, maxPixelSize: targetPixelSize)
                    }
                    .retryingWhenNetworkReturns(if: status != .loaded) {
                        retries = 0
                        attempt += 1
                    }
                    .task(id: status) {
                        guard status == .failed, retries < Self.retryPauses.count else { return }
                        do {
                            try await Task.sleep(for: Self.retryPauses[retries])
                        } catch {
                            return
                        }
                        retries += 1
                        attempt += 1
                    }
            }
        }
        .onChange(of: currentKey) { _, newKey in
            retries = 0
            if loadedKey != newKey {
                loadedKey = nil
                loadedImage = nil
            }
            failedError = nil
            status = .loading
        }
    }

    private func fetchAndDecode(for targetURL: URL, maxPixelSize: Int) async {
        let key = "\(targetURL.absoluteString)#\(maxPixelSize)"
        if let cached = SharedDecodedArtworkCache.image(for: targetURL, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled, key == currentKey else { return }
            loadedKey = key
            loadedImage = cached
            status = .loaded
            return
        }
        guard let data = await SmartArtworkStore.shared.fetchData(for: targetURL) else {
            if Task.isCancelled || key != currentKey { return }
            let err = URLError(.resourceUnavailable)
            failedError = err
            status = .failed
            return
        }
        if Task.isCancelled || key != currentKey { return }
        let decodedCG: CGImage? = await Task.detached(priority: .userInitiated) {
            decodeThumbnailCGImage(from: data, maxPixelSize: maxPixelSize)
        }.value
        if Task.isCancelled || key != currentKey { return }
        if let decodedCG {
            SharedDecodedArtworkCache.store(decodedCG, for: targetURL, maxPixelSize: maxPixelSize)
            loadedKey = key
            loadedImage = Image(decorative: decodedCG, scale: 1.0)
            failedError = nil
            status = .loaded
        } else {
            let err = URLError(.cannotDecodeContentData)
            failedError = err
            status = .failed
        }
    }
}
