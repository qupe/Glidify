//
//  RetryingAsyncImage.swift
//  Spotifly
//
//  A cached, off-main-thread image loader that retries when the network returns.
//

import AppKit
import ImageIO
import SwiftUI

private final class CachedArtworkEntry: NSObject {
    let image: Image
    init(_ image: Image) {
        self.image = image
    }
}

@MainActor
private enum DecodedArtworkCache {
    static let cache: NSCache<NSString, CachedArtworkEntry> = {
        let c = NSCache<NSString, CachedArtworkEntry>()
        c.countLimit = 350
        c.totalCostLimit = 36 * 1_048_576
        SmartCacheManager.shared.registerMemoryTrimHandler {
            c.removeAllObjects()
        }
        return c
    }()

    static func cacheKey(url: URL, maxPixelSize: Int) -> NSString {
        "\(url.absoluteString)#\(maxPixelSize)" as NSString
    }

    static func cachedImage(for url: URL, maxPixelSize: Int) -> Image? {
        cache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize))?.image
    }

    static func store(_ image: Image, for url: URL, maxPixelSize: Int) {
        let cost = max(1024, maxPixelSize * maxPixelSize * 4)
        cache.setObject(CachedArtworkEntry(image), forKey: cacheKey(url: url, maxPixelSize: maxPixelSize), cost: cost)
    }
}

/// Eagerly decodes and downsamples images off the main thread via ImageIO so Core Animation
/// never stalls the main thread decompressing full 640px JPEGs during scrolling or tab switches.
nonisolated func decodeThumbnailImage(from data: Data, maxPixelSize: Int) -> Image? {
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
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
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
        return DecodedArtworkCache.cachedImage(for: url, maxPixelSize: targetPixelSize)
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
        if let cached = DecodedArtworkCache.cachedImage(for: targetURL, maxPixelSize: maxPixelSize) {
            guard !Task.isCancelled, key == currentKey else { return }
            loadedKey = key
            loadedImage = cached
            status = .loaded
            return
        }
        if let data = await SmartArtworkStore.shared.cachedData(for: targetURL) {
            let diskDecoded: Image? = await Task.detached(priority: .userInitiated) {
                decodeThumbnailImage(from: data, maxPixelSize: maxPixelSize)
            }.value
            if Task.isCancelled || key != currentKey { return }
            if let diskDecoded {
                DecodedArtworkCache.store(diskDecoded, for: targetURL, maxPixelSize: maxPixelSize)
                loadedKey = key
                loadedImage = diskDecoded
                failedError = nil
                status = .loaded
                return
            }
        }
        do {
            var request = URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.timeoutInterval = 15
            let (data, response) = try await SmartArtworkStore.shared.urlSession.data(for: request)
            if Task.isCancelled || key != currentKey { return }
            if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            Task.detached(priority: .utility) {
                await SmartArtworkStore.shared.store(data: data, response: response, for: targetURL)
            }
            let decoded: Image? = await Task.detached(priority: .userInitiated) {
                decodeThumbnailImage(from: data, maxPixelSize: maxPixelSize)
            }.value
            if Task.isCancelled || key != currentKey { return }
            if let decoded {
                DecodedArtworkCache.store(decoded, for: targetURL, maxPixelSize: maxPixelSize)
                loadedKey = key
                loadedImage = decoded
                failedError = nil
                status = .loaded
            } else {
                let err = URLError(.cannotDecodeContentData)
                failedError = err
                status = .failed
            }
        } catch {
            if Task.isCancelled || key != currentKey { return }
            failedError = error
            if (error as? URLError)?.code == .notConnectedToInternet {
                status = .loading
            } else {
                failedError = error
                status = .failed
            }
        }
    }
}
