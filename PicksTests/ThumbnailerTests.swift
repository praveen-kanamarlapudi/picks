import AppKit
import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import PicksCore

final class ThumbnailerTests: XCTestCase {
    func testLoupeDecodeKeepsFullPixelSize() throws {
        let big = try makeJPEG(width: 2400, height: 1800)
        defer { try? FileManager.default.removeItem(at: big) }
        let full = try XCTUnwrap(Thumbnailer.previewImage(from: big))
        XCTAssertGreaterThan(max(full.size.width, full.size.height), 1000)
        let thumb = try XCTUnwrap(Thumbnailer.thumbnail(from: big, maxPixel: 256))
        XCTAssertLessThan(max(thumb.size.width, thumb.size.height), 300)
    }

    func testFittedLoupeUsesDisplayPixelsAndKeepsZoomAtNativeSize() throws {
        let file = try makeJPEG(width: 1800, height: 1200)
        defer { try? FileManager.default.removeItem(at: file) }
        let bounds = CGSize(width: 1400, height: 600)
        let fit = try XCTUnwrap(Thumbnailer.previewImage(from: file, fitting: bounds))
        XCTAssertEqual(fit.size, CGSize(width: 900, height: 600))
        let native = try XCTUnwrap(Thumbnailer.previewImage(from: file))
        XCTAssertGreaterThanOrEqual(native.size.width, 1800)
        let larger = CGSize(width: 8000, height: 6000)
        let small = try XCTUnwrap(Thumbnailer.previewImage(from: file, fitting: larger))
        XCTAssertEqual(small.size, native.size)
    }

    func testPortraitLoupeFitsAfterApplyingOrientation() throws {
        let file = try makeJPEG(width: 1800, height: 1200, orientation: 8)
        defer { try? FileManager.default.removeItem(at: file) }
        let bounds = CGSize(width: 1400, height: 600)
        let fit = try XCTUnwrap(Thumbnailer.previewImage(from: file, fitting: bounds))
        XCTAssertEqual(fit.size, CGSize(width: 400, height: 600))
        let native = try XCTUnwrap(Thumbnailer.previewImage(from: file))
        XCTAssertGreaterThanOrEqual(native.size.height, 1800)
    }

    func testCameraPreviewRejectsMissingOrTinyEmbeddedImages() throws {
        for embedded in [false, true] {
            let file = try makeJPEG(width: 1500, height: 1000, embedThumbnail: embedded)
            defer { try? FileManager.default.removeItem(at: file) }
            XCTAssertNil(Thumbnailer.cameraPreview(from: file))
        }
    }

    func testThumbnailIsCappedAndNeverFullSize() throws {
        let big = try makeJPEG(width: 2400, height: 1800)
        defer { try? FileManager.default.removeItem(at: big) }
        let thumb = try XCTUnwrap(Thumbnailer.thumbnail(from: big, maxPixel: 256))
        XCTAssertLessThanOrEqual(max(thumb.size.width, thumb.size.height), 256 + 1)
    }

    func testGridTargetUsesDisplayScaleAndStableSizeBuckets() {
        let size = CGSize(width: 286, height: 214.5)
        let retina = Thumbnailer.gridTarget(size: size, displayScale: 2)
        XCTAssertEqual(retina, CGSize(width: 640, height: 480))
        XCTAssertEqual(Thumbnailer.gridTarget(size: CGSize(width: 287, height: 215), displayScale: 2), retina)
        XCTAssertLessThan(Thumbnailer.gridTarget(size: size, displayScale: 1).width, retina.width)
    }

    func testGridUpgradesFilmstripAndSmallerGridCacheInBothOrientations() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = CGSize(width: 640, height: 480)
        let larger = CGSize(width: 1024, height: 768)
        for orientation in [1, 8] {
            let file = try makeJPEG(width: 1800, height: 1200, orientation: orientation)
            defer { try? FileManager.default.removeItem(at: file) }
            let key = file.lastPathComponent
            let small = await Thumbnailer.tile(from: file, cacheDir: dir, key: key)
            XCTAssertLessThan(try XCTUnwrap(small).size.width, target.width)
            XCTAssertNil(Thumbnailer.memoryTile(cacheDir: dir, key: key, covering: target))

            let grid = await Thumbnailer.tile(from: file, cacheDir: dir, key: key, covering: target)
            let expected = orientation == 8 ? CGSize(width: 640, height: 960) : CGSize(width: 720, height: 480)
            XCTAssertEqual(grid?.size, expected)
            XCTAssertEqual(Thumbnailer.memoryTile(cacheDir: dir, key: key, covering: target)?.size, expected)
            XCTAssertEqual(Thumbnailer.memoryTile(cacheDir: dir, key: key)?.size, small?.size)

            Thumbnailer.clearMemory()
            let resized = await Thumbnailer.tile(from: file, cacheDir: dir, key: key, covering: larger)
            let newSize = try XCTUnwrap(resized).size
            XCTAssertGreaterThanOrEqual(newSize.width, larger.width)
            XCTAssertGreaterThanOrEqual(newSize.height, larger.height)

            try FileManager.default.removeItem(at: file)
            Thumbnailer.clearMemory()
            let cached = await Thumbnailer.tile(from: file, cacheDir: dir, key: key, covering: target)
            XCTAssertEqual(cached?.size, expected)
        }
    }

    func testGridReplacesCloudPreviewAfterDownload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try makeJPEG(width: 1800, height: 1200, orientation: 8)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: file)
        }
        let small = try XCTUnwrap(Thumbnailer.tileImage(from: file, maxPixel: 128))
        let target = CGSize(width: 640, height: 480)
        let remote = await Thumbnailer.tile(
            from: file, cacheDir: dir, key: "A", covering: target,
            isDataless: { _ in true }, cloudThumbnail: { _, _ in small }
        )
        XCTAssertEqual(remote?.size.height, 128)
        XCTAssertNil(Thumbnailer.memoryTile(cacheDir: dir, key: "A", covering: target))
        let local = await Thumbnailer.tile(
            from: file, cacheDir: dir, key: "A", covering: target,
            isDataless: { _ in false }, cloudThumbnail: { _, _ in XCTFail("Original is local"); return nil }
        )
        XCTAssertEqual(local?.size, CGSize(width: 640, height: 960))
    }

    /// Camera JPEGs carry a ~160 px thumbnail. A tile must not use it and come out blurry.
    func testTileIgnoresEmbeddedThumbnailSmallerThanTheTile() throws {
        let url = try makeJPEG(width: 2400, height: 1800, embedThumbnail: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let embedded = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ] as CFDictionary))
        XCTAssertLessThan(max(embedded.width, embedded.height), 256, "fixture should embed a small thumbnail")

        let tile = try XCTUnwrap(Thumbnailer.tileImage(from: url, maxPixel: 256))
        XCTAssertEqual(max(tile.width, tile.height), 256)
    }

    func testTileIsCachedOnDiskAndReadBackWithoutTheSource() async throws {
        let big = try makeJPEG(width: 800, height: 600)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("thumbs-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: big)
            try? FileManager.default.removeItem(at: dir)
        }
        let first = await Thumbnailer.tile(from: big, cacheDir: dir, key: "a/b", maxPixel: 128)
        let made = try XCTUnwrap(first)
        XCTAssertLessThanOrEqual(max(made.size.width, made.size.height), 128 + 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("a_b.jpg").path))

        try FileManager.default.removeItem(at: big)
        Thumbnailer.clearMemory()
        let second = await Thumbnailer.tile(from: big, cacheDir: dir, key: "a/b", maxPixel: 128)
        let fromDisk = try XCTUnwrap(second)
        XCTAssertEqual(fromDisk.size.width, made.size.width, accuracy: 1)
        XCTAssertNotNil(Thumbnailer.memoryTile(cacheDir: dir, key: "a/b"))
    }

    func testMemoryCacheDoesNotBleedAcrossEvents() async throws {
        let a = try makeJPEG(width: 400, height: 300, color: .red)
        let b = try makeJPEG(width: 400, height: 300, color: .blue)
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("thumbs-a-\(UUID().uuidString)")
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("thumbs-b-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: a)
            try? FileManager.default.removeItem(at: b)
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let tileA = await Thumbnailer.tile(from: a, cacheDir: dirA, key: "1", maxPixel: 64)
        let tileB = await Thumbnailer.tile(from: b, cacheDir: dirB, key: "1", maxPixel: 64)
        let fromA = try XCTUnwrap(tileA)
        let fromB = try XCTUnwrap(tileB)
        XCTAssertNotEqual(fromA.tiffRepresentation, fromB.tiffRepresentation)
        let tileAgain = await Thumbnailer.tile(from: a, cacheDir: dirA, key: "1", maxPixel: 64)
        let againA = try XCTUnwrap(tileAgain)
        XCTAssertEqual(againA.tiffRepresentation, fromA.tiffRepresentation)
    }

    func testCloudOnlyTileUsesProviderCacheUntilOriginalIsLocal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = try makeJPEG(width: 800, height: 600)
        defer {
            try? FileManager.default.removeItem(at: local)
            try? FileManager.default.removeItem(at: dir)
        }
        let small = try XCTUnwrap(Thumbnailer.tileImage(from: local, maxPixel: 128))
        // No file exists at this URL. Only a provider thumbnail can succeed.
        let placeholder = dir.appendingPathComponent("only-in-drive.ARW")
        let key = "RAW/only-in-drive.ARW"
        let first = await Thumbnailer.tile(
            from: placeholder, cacheDir: dir, key: key, isDataless: { _ in true },
            cloudThumbnail: { url, size in
                XCTAssertEqual(url, placeholder)
                XCTAssertEqual(size, Thumbnailer.gridPixel)
                return small
            }
        )
        XCTAssertEqual(first?.size.width, 128)
        XCTAssertNil(Thumbnailer.memoryTile(cacheDir: dir, key: key))

        Thumbnailer.clearMemory()
        let second = await Thumbnailer.tile(
            from: placeholder, cacheDir: dir, key: key, isDataless: { _ in true },
            cloudThumbnail: { _, _ in XCTFail("Expected a disk hit"); return nil }
        )
        XCTAssertEqual(second?.size.width, 128)

        let offline = await Thumbnailer.tile(
            from: placeholder, cacheDir: dir, key: key, allowOriginalRead: false,
            isDataless: { _ in false },
            cloudThumbnail: { _, _ in XCTFail("Expected an offline preview"); return nil }
        )
        XCTAssertEqual(offline?.size.width, 128)

        let upgraded = await Thumbnailer.tile(
            from: local, cacheDir: dir, key: key, isDataless: { _ in false },
            cloudThumbnail: { _, _ in XCTFail("Local files skip Quick Look"); return nil }
        )
        XCTAssertEqual(upgraded?.size.width, 256)
        Thumbnailer.clearMemory()
        let fullTile = await Thumbnailer.tile(
            from: placeholder, cacheDir: dir, key: key,
            isDataless: { _ in XCTFail("Expected cache hit before stat"); return true },
            cloudThumbnail: { _, _ in XCTFail("Expected a full tile"); return nil }
        )
        XCTAssertEqual(fullTile?.size.width, 256)
    }

    func testMissingCloudThumbnailFallsBackOnlyWhenOriginalReadIsAllowed() async throws {
        let original = try makeJPEG(width: 800, height: 600)
        defer { try? FileManager.default.removeItem(at: original) }
        let preview = await Thumbnailer.tile(
            from: original, cacheDir: nil, key: "", allowOriginalRead: false,
            isDataless: { _ in true }, cloudThumbnail: { _, _ in nil }
        )
        XCTAssertNil(preview)
        let grid = await Thumbnailer.tile(
            from: original, cacheDir: nil, key: "",
            isDataless: { _ in true }, cloudThumbnail: { _, _ in nil }
        )
        XCTAssertEqual(grid?.size.width, 256)
    }

    func testCancelledCloudThumbnailCannotStartFallbackOrPopulateCache() async throws {
        let original = try makeJPEG(width: 800, height: 600)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: dir)
        }
        let started = OSAllocatedUnfairLock(initialState: false)
        let request = Task {
            await Thumbnailer.tile(
                from: original, cacheDir: dir, key: "A", isDataless: { _ in true },
                cloudThumbnail: { _, _ in
                    started.withLock { $0 = true }
                    try? await Task.sleep(for: .seconds(5))
                    return nil
                }
            )
        }
        try await waitUntil { started.withLock { $0 } }
        request.cancel()
        let result = await request.value
        XCTAssertNil(result)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// A regular file counted as dataless would send every tile to the slow download lane.
    func testRegularAndMissingFilesAreNotDataless() throws {
        let file = try makeJPEG(width: 10, height: 10)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertFalse(CloudFile.isDataless(file))
        XCTAssertFalse(CloudFile.isDataless(file.appendingPathExtension("missing")))
    }

    // MARK: - ThumbQueue

    func testQueueNeverRunsMoreThanItsWidth() async {
        let queue = ThumbQueue(width: 2)
        let load = OSAllocatedUnfairLock(initialState: (now: 0, peak: 0))
        let results = await withTaskGroup(of: Int?.self, returning: [Int].self) { group in
            for i in 0..<8 {
                group.addTask {
                    await queue.run {
                        load.withLock { $0.now += 1; $0.peak = max($0.peak, $0.now) }
                        Thread.sleep(forTimeInterval: 0.02)
                        load.withLock { $0.now -= 1 }
                        return i
                    }
                }
            }
            var done: [Int] = []
            for await value in group { if let value { done.append(value) } }
            return done
        }
        XCTAssertEqual(results.sorted(), Array(0..<8))
        XCTAssertLessThanOrEqual(load.withLock { $0.peak }, 2)
    }

    func testQueueRunsNewestRequestFirst() async throws {
        let queue = ThumbQueue(width: 1)
        let (blocker, release) = try await occupy(queue)
        let order = OSAllocatedUnfairLock(initialState: [String]())
        var waiting: [Task<Int?, Never>] = []
        for name in ["first", "second", "third"] {
            waiting.append(Task { await queue.run { order.withLock { $0.append(name) }; return 1 } })
            let expected = waiting.count
            try await waitUntil { queue.pendingCount == expected }
        }
        release()
        _ = await blocker.value
        for task in waiting { _ = await task.value }
        XCTAssertEqual(order.withLock { $0 }, ["third", "second", "first"])
    }

    func testCancelledRequestIsDroppedWithoutRunning() async throws {
        let queue = ThumbQueue(width: 1)
        let (blocker, release) = try await occupy(queue)
        let ran = OSAllocatedUnfairLock(initialState: false)
        let request = Task { await queue.run { ran.withLock { $0 = true }; return 1 } }
        try await waitUntil { queue.pendingCount == 1 }

        request.cancel()
        let result = await request.value
        XCTAssertNil(result)
        XCTAssertEqual(queue.pendingCount, 0)

        release()
        _ = await blocker.value
        XCTAssertFalse(ran.withLock { $0 })
    }

    /// Fills the queue's only slot until `release` is called.
    private func occupy(_ queue: ThumbQueue) async throws -> (Task<Int?, Never>, @Sendable () -> Void) {
        let gate = DispatchSemaphore(value: 0)
        let started = OSAllocatedUnfairLock(initialState: false)
        let blocker = Task {
            await queue.run {
                started.withLock { $0 = true }
                gate.wait()
                return 0
            }
        }
        try await waitUntil { started.withLock { $0 } }
        return (blocker, { gate.signal() })
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private func makeJPEG(
        width: Int,
        height: Int,
        color: NSColor = .gray,
        embedThumbnail: Bool = false,
        orientation: Int = 1
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("big-\(UUID().uuidString).jpg")
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        color.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        image.unlockFocus()
        var rect = NSRect(x: 0, y: 0, width: width, height: height)
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: &rect, context: nil, hints: nil))
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, [
            kCGImageDestinationEmbedThumbnail: embedThumbnail,
            kCGImagePropertyOrientation: orientation
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }
}
