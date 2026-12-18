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
        c.countLimit = 600
        return c
    }()

    static func cacheKey(url: URL, maxPixelSize: Int) -> NSString {
        "\(url.absoluteString)#\(maxPixelSize)" as NSString
    }

    static func cachedImage(for url: URL, maxPixelSize: Int) -> Image? {
        cache.object(forKey: cacheKey(url: url, maxPixelSize: maxPixelSize))?.image
    }

    static func store(_ image: Image, for url: URL, maxPixelSize: Int) {
        cache.setObject(CachedArtworkEntry(image), forKey: cacheKey(url: url, maxPixelSize: maxPixelSize))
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
        let request = URLRequest(url: targetURL, cachePolicy: .returnCacheDataElseLoad)
        let urlCachedDecoded: Image? = await Task.detached(priority: .userInitiated) {
            guard let cached = URLCache.shared.cachedResponse(for: request) else { return nil }
            return decodeThumbnailImage(from: cached.data, maxPixelSize: maxPixelSize)
        }.value
        if Task.isCancelled || key != currentKey { return }
        if let urlCachedDecoded {
            DecodedArtworkCache.store(urlCachedDecoded, for: targetURL, maxPixelSize: maxPixelSize)
            loadedKey = key
            loadedImage = urlCachedDecoded
            failedError = nil
            status = .loaded
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if Task.isCancelled || key != currentKey { return }
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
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
