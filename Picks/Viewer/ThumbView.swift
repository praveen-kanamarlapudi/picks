import PicksCore
import SwiftUI

/// Fills the size the parent proposes. Never grows to the original photo’s pixels.
struct ThumbView: View {
    let url: URL?
    var cacheKey: String = ""
    var cacheDir: URL?
    var isGrid = false

    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var displayedURL: URL?

    private struct Request: Equatable {
        let url: URL?
        let key: String
        let dir: URL?
        let pixels: CGSize?
    }

    var body: some View {
        GeometryReader { geo in
            let pixels = isGrid ? Thumbnailer.gridTarget(size: geo.size, displayScale: displayScale) : nil
            ZStack {
                Color.white.opacity(0.06)
                if let image, displayedURL == url {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }
            .task(id: Request(url: url, key: cacheKey, dir: cacheDir, pixels: pixels)) {
                guard let url else { return }
                if displayedURL != url {
                    image = nil
                    displayedURL = url
                }
                if let cacheDir, let hit = Thumbnailer.memoryTile(cacheDir: cacheDir, key: cacheKey, covering: pixels) {
                    image = hit
                    return
                }

                let wasRemote = isGrid ? await PhotoLoader.isRemote(url) : false
                let loaded = await Thumbnailer.tile(from: url, cacheDir: cacheDir, key: cacheKey, covering: pixels) { small in
                    // Preserve the previous sharp tile during column or window size changes.
                    if !Task.isCancelled, image == nil { image = small }
                }
                guard !Task.isCancelled else { return }
                if let loaded { image = loaded }

                // A visible cell can outlive a Finder download. Only watch cloud
                // placeholders, and stop immediately when the cell scrolls away.
                guard wasRemote, let pixels else { return }
                if let loaded, loaded.size.width >= pixels.width, loaded.size.height >= pixels.height { return }
                while await PhotoLoader.isRemote(url) {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                let local = await Thumbnailer.tile(from: url, cacheDir: cacheDir, key: cacheKey, covering: pixels)
                if !Task.isCancelled, let local { image = local }
            }
        }
        .clipShape(Rectangle())
        .contentShape(Rectangle())
    }
}
