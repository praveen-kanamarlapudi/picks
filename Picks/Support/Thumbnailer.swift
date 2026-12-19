import AppKit
import Foundation
import ImageIO
import os
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Small stills for grid / filmstrip. Never returns a full-resolution original.
public enum Thumbnailer: Sendable {
    /// Base size for the filmstrip, covers and fast placeholders.
    public static let gridPixel = 256

    /// The grid crops to 4:3. Round up in physical pixels so resizing doesn't
    /// create a new cache entry for every point of window width.
    public static func gridTarget(size: CGSize, displayScale: CGFloat) -> CGSize {
        let width = max(size.width, size.height * 4 / 3) * displayScale
        let bucket = min(2048, max(128, ceil(width / 128) * 128))
        return CGSize(width: bucket, height: bucket * 3 / 4)
    }

    public static func thumbnail(from source: URL, maxPixel: Int = gridPixel) -> NSImage? {
        decode(from: source, maxPixel: maxPixel).map(nsImage)
    }

    /// Render the original at the physical pixel size it occupies, or at native
    /// resolution for zoom. Never reuse a grid thumbnail as the final image.
    public static func previewImage(from source: URL, fitting pixels: CGSize? = nil) -> NSImage? {
        decode(from: source, maxPixel: nil, fitting: pixels).map(nsImage)
    }

    /// Ask ImageIO for the embedded first frame without requesting a full render.
    public static func cameraPreview(from source: URL) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3072,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              max(cg.width, cg.height) >= 1024 else { return nil }
        return nsImage(cg)
    }

    /// A tile that is already in memory, so a tile scrolling back into view shows at once
    /// instead of blanking first.
    public static func memoryTile(cacheDir: URL, key: String, covering pixels: CGSize? = nil) -> NSImage? {
        guard !key.isEmpty else { return nil }
        let entry = CacheEntry(dir: cacheDir, key: key, covering: pixels)
        return ThumbMemory.shared.image(for: entry.memoryKey)
    }

    /// Opening a placeholder with ImageIO can download the entire RAW. Ask the File
    /// Provider for its thumbnail through Quick Look before falling back to that read.
    public static func tile(
        from source: URL,
        cacheDir: URL?,
        key: String,
        maxPixel: Int = gridPixel,
        allowOriginalRead: Bool = true,
        covering pixels: CGSize? = nil,
        placeholder: (@MainActor @Sendable (NSImage) -> Void)? = nil
    ) async -> NSImage? {
        await tile(from: source, cacheDir: cacheDir, key: key, maxPixel: maxPixel,
                   allowOriginalRead: allowOriginalRead, covering: pixels, placeholder: placeholder,
                   isDataless: CloudFile.isDataless, cloudThumbnail: quickLookThumbnail)
    }

    static func tile(
        from source: URL,
        cacheDir: URL?,
        key: String,
        maxPixel: Int = gridPixel,
        allowOriginalRead: Bool = true,
        covering pixels: CGSize? = nil,
        placeholder: (@MainActor @Sendable (NSImage) -> Void)? = nil,
        isDataless: @Sendable (URL) -> Bool,
        cloudThumbnail: @Sendable (URL, Int) async -> CGImage?
    ) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let dir = key.isEmpty ? nil : cacheDir
        let entry = dir.map { CacheEntry(dir: $0, key: key, covering: pixels) }
        if let entry, let hit = readCache(entry) { return hit }

        // An existing 256px tile can fill a gap while a local grid tile decodes.
        // It must never count as a full-size hit for a Retina cell.
        let base = pixels == nil ? entry : dir.map { CacheEntry(dir: $0, key: key) }
        let small = pixels == nil ? nil : base.flatMap(readCache)
        let remote = isDataless(source)
        if remote || !allowOriginalRead {
            if let small { return small }
            // Drive can return a smaller, cropped preview. Keep it separate so that
            // once the original is on disk, the next request makes a proper tile.
            let preview = base?.cloudPreview
            if let preview, let hit = readCache(preview) { return hit }
            guard remote, !Task.isCancelled else { return nil }
            if let cg = await cloudThumbnail(source, maxPixel) {
                guard !Task.isCancelled else { return nil }
                return cache(cg, entry: preview)
            }
        }

        // The loupe is already opening the original in parallel. A placeholder
        // there should never trigger a second read or delay the full image.
        guard allowOriginalRead, !Task.isCancelled else { return nil }
        if let small, let placeholder { await placeholder(small) }
        let lane = remote ? ThumbQueue.downloads : ThumbQueue.decodes
        return await lane.run { () -> NSImage? in
            if let entry, let hit = ThumbMemory.shared.image(for: entry.memoryKey) { return hit }
            guard let cg = tileImage(from: source, maxPixel: maxPixel, covering: pixels) else {
                return small ?? base.flatMap { readCache($0.cloudPreview) }
            }
            return cache(cg, entry: entry)
        }
    }

    private static func quickLookThumbnail(_ url: URL, maxPixel: Int) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: maxPixel, height: maxPixel),
            scale: 1, representationTypes: .thumbnail
        )
        let generator = QLThumbnailGenerator.shared
        // A provider may stall or never call back after cancellation. Finish our
        // wait independently so a visible tile can still use the download queue.
        let images = AsyncStream<CGImage> { result in
            generator.generateBestRepresentation(for: request) { representation, _ in
                if let representation, representation.type == .thumbnail {
                    result.yield(representation.cgImage)
                }
                result.finish()
            }
            let timeout = Task {
                // Dense grids can have over 100 requests queued at the provider.
                // Give those time to finish before attempting full-file reads.
                try await Task.sleep(for: .seconds(15))
                result.finish()
            }
            result.onTermination = { _ in timeout.cancel() }
        }
        for await image in images { return image }
        generator.cancel(request)
        return nil
    }

    public static func clearMemory() {
        ThumbMemory.shared.removeAll()
    }

    /// Tile pixels. A RAW carries the camera's JPEG preview, and reading that is about ten
    /// times faster than developing the RAW (12 ms vs 120 ms for a 25 MB Sony ARW). A
    /// camera JPEG's own embedded thumbnail is only ~160 px, so anything smaller than the
    /// tile is decoded from the full image instead.
    static func tileImage(from source: URL, maxPixel: Int, covering pixels: CGSize? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let limit = pixels.flatMap { pixelLimit(of: src, pixels: $0, fill: true) } ?? maxPixel
        if let embedded = thumbnail(of: src, maxPixel: limit, fromFullImage: false),
           max(embedded.width, embedded.height) >= limit - 1 {
            return embedded
        }
        return thumbnail(of: src, maxPixel: limit, fromFullImage: true)
    }

    /// ImageIO's thumbnail API applies orientation. Its limit is a single longest
    /// edge, so first fit the upright image to the two dimensions of the screen.
    private static func decode(from source: URL, maxPixel: Int?, fitting pixels: CGSize? = nil) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        guard let limit = maxPixel ?? pixelLimit(of: src, pixels: pixels, fill: false) else { return nil }
        return thumbnail(of: src, maxPixel: limit, fromFullImage: true)
    }

    private static func pixelLimit(of src: CGImageSource, pixels: CGSize?, fill: Bool) -> Int? {
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        guard let width = props?[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = props?[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let orientation = props?[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let native = max(width, height)
        guard let pixels else { return native }
        let x = pixels.width / CGFloat(rotated ? height : width)
        let y = pixels.height / CGFloat(rotated ? width : height)
        let scale = fill ? max(x, y) : min(x, y)
        guard scale > 0 else { return nil }
        return Int(ceil(CGFloat(native) * min(scale, 1)))
    }

    /// Without `fromFullImage`, ImageIO uses a preview embedded in the file when there is one.
    private static func thumbnail(of src: CGImageSource, maxPixel: Int, fromFullImage: Bool) -> CGImage? {
        let source = fromFullImage
            ? kCGImageSourceCreateThumbnailFromImageAlways
            : kCGImageSourceCreateThumbnailFromImageIfAbsent
        let opts: [CFString: Any] = [
            source: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    private struct CacheEntry: Sendable {
        let file: URL
        let memoryKey: String

        init(dir: URL, key: String, covering pixels: CGSize? = nil) {
            let dir = pixels.map {
                dir.appendingPathComponent("grid-\(Int($0.width))x\(Int($0.height))", isDirectory: true)
            } ?? dir
            let safe = key
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            file = dir.appendingPathComponent("\(safe).jpg", isDirectory: false)
            // Disk is per-event already. Memory was only keyed by row ID, so dump A’s
            // photo 1 was shown for dump B’s photo 1 after switching events.
            memoryKey = "\(dir.path)/\(safe)"
        }

        var cloudPreview: CacheEntry {
            let dir = file.deletingLastPathComponent().appendingPathComponent("cloud", isDirectory: true)
            return CacheEntry(dir: dir, key: file.deletingPathExtension().lastPathComponent)
        }
    }

    private static func readCache(_ entry: CacheEntry) -> NSImage? {
        if let hit = ThumbMemory.shared.image(for: entry.memoryKey) { return hit }
        guard FileManager.default.fileExists(atPath: entry.file.path),
              let src = CGImageSourceCreateWithURL(entry.file as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              cg.width > 1 else {
            return nil
        }
        let image = nsImage(cg)
        ThumbMemory.shared.store(image, for: entry.memoryKey)
        return image
    }

    private static func cache(_ cg: CGImage, entry: CacheEntry?) -> NSImage {
        let image = nsImage(cg)
        if let entry {
            ThumbMemory.shared.store(image, for: entry.memoryKey)
            writeCache(cg, to: entry.file)
        }
        return image
    }

    private static func writeCache(_ cg: CGImage, to file: URL) {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (data as Data).write(to: file, options: .atomic)
    }

    private static func nsImage(_ cg: CGImage) -> NSImage {
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

/// Runs tile decodes a few at a time, newest request first.
///
/// Work runs on GCD threads, not Swift's cooperative pool: reading a Drive file that is not
/// on disk yet blocks for seconds, and blocked pool threads would also hold up cached tiles
/// and the loupe. The newest request runs first because the tile that just scrolled into
/// view is the one being looked at. A request whose task is cancelled before it starts
/// (its tile scrolled away) is dropped without running.
public final class ThumbQueue: Sendable {
    /// Files already on disk: a few milliseconds of CPU each.
    public static let decodes = ThumbQueue(width: 4, label: "decodes")
    /// Files still only in Drive: each read downloads the whole file first.
    public static let downloads = ThumbQueue(width: 3, label: "downloads")

    private final class Job: @unchecked Sendable {
        // Guarded by the owning queue's `state` lock.
        var cancelled = false
        var finish: (@Sendable (_ run: Bool) -> Void)?
    }

    private struct State: Sendable {
        var pending: [Job] = []
        var running = 0
    }

    private let width: Int
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let workers: DispatchQueue

    public init(width: Int, label: String = "thumbs") {
        self.width = max(1, width)
        workers = DispatchQueue(label: "app.picks.\(label)", qos: .userInitiated, attributes: .concurrent)
    }

    /// Requests waiting for a slot.
    var pendingCount: Int { state.withLock { $0.pending.count } }

    /// Runs `work` when a slot is free. Returns nil without running it if the calling task
    /// is cancelled first.
    public func run<T: Sendable>(_ work: @escaping @Sendable () -> T?) async -> T? {
        let job = Job()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<T?, Never>) in
                let queued = state.withLock { state in
                    guard !job.cancelled else { return false }
                    job.finish = { run in done.resume(returning: run ? work() : nil) }
                    state.pending.append(job)
                    return true
                }
                if queued {
                    pump()
                } else {
                    done.resume(returning: nil)
                }
            }
        } onCancel: {
            let drop = state.withLock { state -> (@Sendable (Bool) -> Void)? in
                job.cancelled = true
                guard let i = state.pending.firstIndex(where: { $0 === job }) else { return nil }
                state.pending.remove(at: i)
                let finish = job.finish
                job.finish = nil
                return finish
            }
            drop?(false)
        }
    }

    private func pump() {
        let started = state.withLock { state in
            var started: [Job] = []
            while state.running < width, let job = state.pending.popLast() {
                state.running += 1
                started.append(job)
            }
            return started
        }
        for job in started {
            workers.async {
                let (finish, run) = self.state.withLock { _ in
                    let finish = job.finish
                    job.finish = nil
                    return (finish, !job.cancelled)
                }
                finish?(run)
                self.state.withLock { $0.running -= 1 }
                self.pump()
            }
        }
    }
}

final class ThumbMemory: @unchecked Sendable {
    static let shared = ThumbMemory()
    private let cache = NSCache<NSString, NSImage>()
    private init() {
        cache.countLimit = 400
        cache.totalCostLimit = 160 * 1024 * 1024
    }
    func image(for key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func store(_ image: NSImage, for key: String) {
        let bytes = Int(image.size.width * image.size.height) * 4
        cache.setObject(image, forKey: key as NSString, cost: bytes)
    }
    func removeAll() { cache.removeAllObjects() }
}
