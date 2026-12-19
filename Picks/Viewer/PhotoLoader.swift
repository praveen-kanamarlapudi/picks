import AppKit
import Foundation
import PicksCore

enum PhotoLoader {
    // An in-flight ImageIO decode can't be cancelled. The next camera preview
    // should never have to wait behind a previous photo's render or download.
    private static let cameraPreviews = ThumbQueue(width: 2, label: "loupe.preview")
    private static let fitted = ThumbQueue(width: 2, label: "loupe.fit")
    private static let originals = ThumbQueue(width: 1, label: "loupe.zoom")
    private static let downloads = ThumbQueue(width: 2, label: "loupe.cloud")

    @MainActor private static let recent: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 8
        cache.totalCostLimit = 192 * 1024 * 1024
        return cache
    }()

    static func isRemote(_ url: URL) async -> Bool {
        CloudFile.isDataless(url)
    }

    // The same path on a reconnected external drive can refer to a different file.
    private static func cacheKey(_ url: URL, pixels: CGSize) async -> String? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        let time = info.st_mtimespec
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(time.tv_sec).\(time.tv_nsec):\(pixels):\(url.path)"
    }

    @MainActor
    static func image(
        at url: URL, remote: Bool, fitting pixels: CGSize?,
        firstFrame: ((NSImage) -> Void)?
    ) async -> NSImage? {
        var key: String?
        if let pixels {
            key = await cacheKey(url, pixels: pixels)
            if let key, let hit = recent.object(forKey: key as NSString) { return hit }
        }

        if let firstFrame, !remote, PathRules.rawExts.contains(url.pathExtension.lowercased()),
           let embedded = await cameraPreviews.run({ Thumbnailer.cameraPreview(from: url) }) {
            guard !Task.isCancelled else { return nil }
            firstFrame(embedded)
        }

        guard !Task.isCancelled else { return nil }
        let queue = remote ? downloads : (pixels == nil ? originals : fitted)
        let result: NSImage? = await queue.run {
            if let image = Thumbnailer.previewImage(from: url, fitting: pixels) { return image }
            guard remote, CloudFile.requestDownload(url) == .downloading else { return nil }
            return Thumbnailer.previewImage(from: url, fitting: pixels)
        }

        // Never keep multi-hundred-MB native zoom renders in the navigation cache.
        if let key, let result, !Task.isCancelled,
           let cg = result.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            recent.setObject(result, forKey: key as NSString, cost: cg.bytesPerRow * cg.height)
        }
        return result
    }
}
