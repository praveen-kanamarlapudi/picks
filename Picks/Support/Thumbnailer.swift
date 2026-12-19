import AppKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// Small stills for grid / filmstrip. Never returns a full-resolution original.
public enum Thumbnailer: Sendable {
    public static let gridPixel = 256

    public static func thumbnail(from source: URL, maxPixel: Int = gridPixel) -> NSImage? {
        decode(from: source, maxPixel: maxPixel).map(nsImage)
    }

    /// Full-resolution still, EXIF/TIFF orientation applied — same upright result as Preview.
    public static func previewImage(from source: URL) -> NSImage? {
        decode(from: source, maxPixel: nil).map(nsImage)
    }

    /// A tile that is already in memory, so a tile scrolling back into view shows at once
    /// instead of blanking first.
    public static func memoryTile(cacheDir: URL, key: String) -> NSImage? {
        guard !key.isEmpty else { return nil }
        return ThumbMemory.shared.image(for: CacheEntry(dir: cacheDir, key: key).memoryKey)
    }

    /// A grid or filmstrip tile: memory cache, then disk cache, then a decode.
    ///
    /// Cached tiles never wait for decodes. Decodes wait in a `ThumbQueue`, and files that
    /// are still only in Drive get their own lane, so one slow download does not hold up
    /// tiles whose files are on disk. If the calling task is cancelled before its decode
    /// starts (the tile scrolled away), the decode is dropped and this returns nil.
    public static func tile(
        from source: URL,
        cacheDir: URL?,
        key: String,
        maxPixel: Int = gridPixel
    ) async -> NSImage? {
        let entry = key.isEmpty ? nil : cacheDir.map { CacheEntry(dir: $0, key: key) }
        if let entry, let hit = ThumbMemory.shared.image(for: entry.memoryKey) { return hit }

        // A small cache read and a stat, never a Drive download, so this skips the queue.
        let lookup = await Task.detached(priority: .userInitiated) { () -> (cached: NSImage?, remote: Bool) in
            if let entry, let cached = readCache(entry) { return (cached, false) }
            return (nil, CloudFile.isDataless(source))
        }.value
        if let cached = lookup.cached { return cached }

        let lane = lookup.remote ? ThumbQueue.downloads : ThumbQueue.decodes
        return await lane.run { () -> NSImage? in
            if let entry, let hit = ThumbMemory.shared.image(for: entry.memoryKey) { return hit }
            guard let cg = tileImage(from: source, maxPixel: maxPixel) else { return nil }
            let image = nsImage(cg)
            if let entry {
                ThumbMemory.shared.store(image, for: entry.memoryKey)
                writeCache(cg, to: entry.file)
            }
            return image
        }
    }

    public static func clearMemory() {
        ThumbMemory.shared.removeAll()
    }

    /// Tile pixels. A RAW carries the camera's JPEG preview, and reading that is about ten
    /// times faster than developing the RAW (12 ms vs 120 ms for a 25 MB Sony ARW). A
    /// camera JPEG's own embedded thumbnail is only ~160 px, so anything smaller than the
    /// tile is decoded from the full image instead.
    static func tileImage(from source: URL, maxPixel: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        if let embedded = thumbnail(of: src, maxPixel: maxPixel, fromFullImage: false),
           max(embedded.width, embedded.height) >= maxPixel {
            return embedded
        }
        return thumbnail(of: src, maxPixel: maxPixel, fromFullImage: true)
    }

    /// `maxPixel == nil` keeps every pixel. ImageIO's thumbnail API is used because
    /// `CreateImageAtIndex` ignores orientation and lays portrait shots on their side.
    private static func decode(from source: URL, maxPixel: Int?) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pixelW = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let pixelH = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let native = max(pixelW, pixelH, 1)
        return thumbnail(of: src, maxPixel: maxPixel ?? native, fromFullImage: true)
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

        init(dir: URL, key: String) {
            let safe = key
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            file = dir.appendingPathComponent("\(safe).jpg")
            // Disk is per-event already. Memory was only keyed by row ID, so dump A’s
            // photo 1 was shown for dump B’s photo 1 after switching events.
            memoryKey = "\(dir.path)/\(safe)"
        }
    }

    private static func readCache(_ entry: CacheEntry) -> NSImage? {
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

    private static func writeCache(_ cg: CGImage, to file: URL) {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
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
        cache.totalCostLimit = 80 * 1024 * 1024
    }
    func image(for key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func store(_ image: NSImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
    func removeAll() { cache.removeAllObjects() }
}
