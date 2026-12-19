import PicksCore
import SwiftUI

/// Fills the size the parent proposes. Never grows to the original photo’s pixels.
struct ThumbView: View {
    let url: URL?
    var cacheKey: String = ""
    var cacheDir: URL?

    @State private var image: NSImage?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.white.opacity(0.06)
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            }
        }
        .clipShape(Rectangle())
        .contentShape(Rectangle())
        .task(id: "\(url?.path ?? "")-\(cacheKey)-\(cacheDir?.path ?? "")") {
            guard let url else {
                image = nil
                return
            }
            if let cacheDir, let hit = Thumbnailer.memoryTile(cacheDir: cacheDir, key: cacheKey) {
                image = hit
                return
            }
            image = nil
            // SwiftUI cancels this task when the tile scrolls away, which drops its decode.
            let loaded = await Thumbnailer.tile(from: url, cacheDir: cacheDir, key: cacheKey)
            // A cancelled task must not overwrite what a newer task for this tile showed.
            if !Task.isCancelled {
                image = loaded
            }
        }
    }
}
