//
//  RetryingAsyncImage.swift
//  Spotifly
//
//  A cached, off-main-thread image loader that retries when the network returns.
//

import AppKit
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

    static func cachedImage(for url: URL) -> Image? {
        cache.object(forKey: url.absoluteString as NSString)?.image
    }

    static func store(_ image: Image, for url: URL) {
        cache.setObject(CachedArtworkEntry(image), forKey: url.absoluteString as NSString)
    }
}

/// Decodes and caches images off the main thread so fast trackpad scrolling in `LazyVStack`
/// renders previously loaded tiles synchronously with zero `AsyncImage` hitching.
struct RetryingAsyncImage<Content: View>: View {
    let url: URL
    @ViewBuilder let content: (AsyncImagePhase) -> Content

    static var retryPauses: [Duration] {
        [.seconds(5), .seconds(30), .seconds(180)]
    }

    private enum Status {
        case loading, loaded, failed
    }

    @State private var loadedURL: URL?
    @State private var loadedImage: Image?
    @State private var failedError: Error?
    @State private var attempt = 0
    @State private var status = Status.loading
    @State private var retries = 0

    private var resolvedImage: Image? {
        if loadedURL == url, let loadedImage {
            return loadedImage
        }
        return DecodedArtworkCache.cachedImage(for: url)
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
                    .task(id: "\(url.absoluteString)-\(attempt)") {
                        await fetchAndDecode(for: url)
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
        .onChange(of: url) { _, newURL in
            retries = 0
            if loadedURL != newURL {
                loadedURL = nil
                loadedImage = nil
            }
            failedError = nil
            status = .loading
        }
    }

    private func fetchAndDecode(for targetURL: URL) async {
        if let cached = DecodedArtworkCache.cachedImage(for: targetURL) {
            guard !Task.isCancelled, targetURL == url else { return }
            loadedURL = targetURL
            loadedImage = cached
            status = .loaded
            return
        }
        let request = URLRequest(url: targetURL, cachePolicy: .returnCacheDataElseLoad)
        let urlCachedDecoded: Image? = await Task.detached(priority: .userInitiated) {
            guard let cached = URLCache.shared.cachedResponse(for: request),
                  let nsImage = NSImage(data: cached.data)
            else { return nil }
            return Image(nsImage: nsImage)
        }.value
        if Task.isCancelled || targetURL != url { return }
        if let urlCachedDecoded {
            DecodedArtworkCache.store(urlCachedDecoded, for: targetURL)
            loadedURL = targetURL
            loadedImage = urlCachedDecoded
            failedError = nil
            status = .loaded
            return
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if Task.isCancelled || targetURL != url { return }
            URLCache.shared.storeCachedResponse(CachedURLResponse(response: response, data: data), for: request)
            let decoded: Image? = await Task.detached(priority: .userInitiated) {
                guard let nsImage = NSImage(data: data) else { return nil }
                return Image(nsImage: nsImage)
            }.value
            if Task.isCancelled || targetURL != url { return }
            if let decoded {
                DecodedArtworkCache.store(decoded, for: targetURL)
                loadedURL = targetURL
                loadedImage = decoded
                failedError = nil
                status = .loaded
            } else {
                let err = URLError(.cannotDecodeContentData)
                failedError = err
                status = .failed
            }
        } catch {
            if Task.isCancelled || targetURL != url { return }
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
