import AppKit
import ImageIO
import SwiftUI

/// Fetches artwork and decodes it at display size, off the main thread.
///
/// AsyncImage decodes full-size images (posters are often 1000–3000 px) on the main
/// thread and forgets them when a row scrolls away, which is what made Home stutter.
/// Here each image is downsampled once with ImageIO and kept in memory; URLCache
/// keeps the original bytes on disk.
final class ImagePipeline: @unchecked Sendable {
    static let shared = ImagePipeline()

    private let memory = NSCache<NSString, NSImage>()
    /// Full-screen backgrounds (≈15 MB each decoded) live apart from posters and stills,
    /// so preloading a few of them on hover can't push the posters out and make scrolling
    /// re-decode them.
    private let large = NSCache<NSString, NSImage>()
    private let session: URLSession
    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private let lock = NSLock()

    private init() {
        memory.totalCostLimit = 400 << 20
        large.totalCostLimit = 150 << 20
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache.shared
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.httpMaximumConnectionsPerHost = 8
        session = URLSession(configuration: cfg)
    }

    private func key(_ url: URL, _ maxPixel: Int) -> String { "\(maxPixel)|\(url.absoluteString)" }

    /// Fetches and prepares images in the background so they're ready before they're shown.
    func prefetch(_ urls: [String], maxPixel: Int) {
        for raw in urls {
            guard let url = URL(string: raw), cached(url, maxPixel: maxPixel) == nil else { continue }
            Task.detached(priority: .utility) { _ = await self.image(url, maxPixel: maxPixel) }
        }
    }

    /// Memory-cache hit only; lets a view show its image on the first frame.
    private func cache(for maxPixel: Int) -> NSCache<NSString, NSImage> { maxPixel > 1200 ? large : memory }

    func cached(_ url: URL, maxPixel: Int) -> NSImage? {
        cache(for: maxPixel).object(forKey: key(url, maxPixel) as NSString)
    }

    func image(_ url: URL, maxPixel: Int) async -> NSImage? {
        let k = key(url, maxPixel)
        if let hit = cache(for: maxPixel).object(forKey: k as NSString) { return hit }

        let (task, started) = joinOrStart(k) { [session] in
            Task.detached(priority: .userInitiated) { () -> NSImage? in
                // An anime's metahub backdrop is swapped for its anime entry's (cached
                // under the original URL, so every screen asking for it gets the swap).
                guard let source = await BackdropSwap.shared.source(for: url),
                      let (data, _) = try? await session.data(from: source) else { return nil }
                return Self.downsample(data, maxPixel: maxPixel)
            }
        }
        let img = await task.value
        guard started else { return img }
        finished(k)
        if let img {
            let cost = Int(img.size.width * img.size.height * 4)
            cache(for: maxPixel).setObject(img, forKey: k as NSString, cost: cost)
        }
        return img
    }

    /// The request already running for this image, or a new one (true: the caller started it).
    private func joinOrStart(_ k: String, _ make: () -> Task<NSImage?, Never>) -> (Task<NSImage?, Never>, Bool) {
        lock.lock()
        defer { lock.unlock() }
        if let running = inFlight[k] { return (running, false) }
        let task = make()
        inFlight[k] = task
        return (task, true)
    }

    private func finished(_ k: String) {
        lock.lock()
        inFlight[k] = nil
        lock.unlock()
    }

    private static func downsample(_ data: Data, maxPixel: Int) -> NSImage? {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts) else { return nil }
        let thumbOpts = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true, // decode now, not on the main thread at draw time
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ] as CFDictionary
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts) else { return nil }
        // Redraw into the display's native format (sRGB, premultiplied BGRA) here, off the
        // main thread. Otherwise Core Animation converts each image's colors on the main
        // thread the first time it's shown, which is what made the first scroll stutter.
        let cg = displayReady(decoded) ?? decoded
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func displayReady(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }
}

/// Artwork view backed by ImagePipeline. `maxPixel` is the longest side to decode;
/// pick roughly 2x the on-screen size for Retina.
struct RemoteImage: View {
    let url: String?
    var contentMode: ContentMode = .fill
    /// Where a `.fit` image sits inside its frame (logos hug the bottom-left).
    var alignment: Alignment = .center
    var maxPixel: Int = 600
    /// Tried when `url` fails to load (dead link, 404).
    var fallbackURL: String? = nil
    /// Whether to draw a grey box while there's no image (off when something sits underneath).
    var showsEmpty = true

    @State private var image: NSImage?

    init(url: String?, contentMode: ContentMode = .fill, alignment: Alignment = .center, maxPixel: Int = 600,
         fallbackURL: String? = nil, showsEmpty: Bool = true) {
        self.url = url
        self.contentMode = contentMode
        self.alignment = alignment
        self.maxPixel = maxPixel
        self.fallbackURL = fallbackURL
        self.showsEmpty = showsEmpty
        _image = State(initialValue: url.flatMap(URL.init(string:)).flatMap { ImagePipeline.shared.cached($0, maxPixel: maxPixel) })
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: contentMode)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                    .transition(.opacity)
            } else if contentMode == .fill, showsEmpty {
                Rectangle().fill(Color.white.opacity(0.06))
            }
        }
        .task(id: [url, fallbackURL].map { $0 ?? "" }.joined(separator: "|")) {
            guard let url, let u = URL(string: url) else { image = nil; return }
            if let hit = ImagePipeline.shared.cached(u, maxPixel: maxPixel) {
                image = hit
                return
            }
            var loaded = await ImagePipeline.shared.image(u, maxPixel: maxPixel)
            if loaded == nil, let f = fallbackURL.flatMap(URL.init(string:)) {
                loaded = await ImagePipeline.shared.image(f, maxPixel: maxPixel)
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { image = loaded }
        }
    }
}
