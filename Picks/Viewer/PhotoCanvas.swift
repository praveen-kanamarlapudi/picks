import AppKit
import PicksCore
import SwiftUI

struct PhotoCanvas: View {
    let url: URL?
    let cacheDir: URL?
    let cacheKey: String
    @Binding var cloudState: CloudFileState
    @Binding var zoom: ZoomSession

    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var preview: NSImage?
    @State private var dragOrigin: CGSize?
    @State private var rendering = false

    var body: some View {
        GeometryReader { geo in
            let viewport = geo.size
            let pixels = zoom.isZoomed ? nil : CGSize(
                width: ceil(viewport.width * displayScale),
                height: ceil(viewport.height * displayScale)
            )
            ZStack {
                if let image {
                    // Reuse the small first frame for the blurred letterbox.
                    Image(nsImage: preview ?? image)
                        .resizable()
                        .interpolation(.low)
                        .scaledToFill()
                        .frame(width: viewport.width + 48, height: viewport.height + 48)
                        .blur(radius: 28)
                        .opacity(0.45)
                        .clipped()
                        .allowsHitTesting(false)
                }
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: viewport.width, height: viewport.height)
                        .scaleEffect(zoom.scale, anchor: .center)
                        .offset(zoom.pan)
                        .animation(.easeOut(duration: 0.14), value: zoom.step)
                } else if let url {
                    placeholder(for: url, viewport: viewport)
                }
            }
            .frame(width: viewport.width, height: viewport.height)
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if image != nil, rendering {
                    ProgressView().controlSize(.small).tint(Theme.gold).padding(12)
                } else if image != nil, cloudState == .missing {
                    Text("Original unavailable").padding(6).background(.regularMaterial)
                }
            }
            .contentShape(Rectangle())
            .gesture(panGesture(viewport: viewport, imageSize: image?.size ?? viewport))
            .simultaneousGesture(pinchGesture(viewport: viewport, imageSize: image?.size ?? viewport))
            .onChange(of: viewport) { _, new in
                zoom.clamp(viewport: new, imageSize: image?.size ?? new)
            }
            .onChange(of: image?.size) { _, _ in
                if let image {
                    zoom.clamp(viewport: viewport, imageSize: image.size)
                }
            }
            .task(id: pixels) {
                if let pixels, pixels.width <= 0 || pixels.height <= 0 { return }
                await load(fitting: pixels)
            }
            .preference(key: ViewportPreference.self, value: viewport)
            .preference(key: ImageSizePreference.self, value: image?.size ?? .zero)
        }
    }

    private func placeholder(for url: URL, viewport: CGSize) -> some View {
        ZStack {
            if let preview {
                Image(nsImage: preview)
                    .resizable()
                    .scaledToFit()
                    .frame(width: viewport.width, height: viewport.height)
            }
            if cloudState == .missing {
                Label("Original unavailable", systemImage: "exclamationmark.triangle")
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            } else {
                ProgressView().tint(Theme.gold)
            }
        }
        .task(id: url) {
            // A slow preview must never delay or replace the full image.
            let tile = await Thumbnailer.tile(
                from: url, cacheDir: cacheDir, key: cacheKey, allowOriginalRead: false
            )
            if !Task.isCancelled, image == nil { preview = tile }
        }
    }

    private func pinchGesture(viewport: CGSize, imageSize: CGSize) -> some Gesture {
        MagnifyGesture()
            .onEnded { value in
                if value.magnification > 1.08 {
                    zoom.zoomIn(cursor: CGPoint(x: viewport.width / 2, y: viewport.height / 2), viewport: viewport, imageSize: imageSize)
                } else if value.magnification < 0.92 {
                    zoom.zoomOut(cursor: CGPoint(x: viewport.width / 2, y: viewport.height / 2), viewport: viewport, imageSize: imageSize)
                }
            }
    }

    private func panGesture(viewport: CGSize, imageSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                guard zoom.isZoomed else { return }
                if dragOrigin == nil { dragOrigin = zoom.pan }
                let origin = dragOrigin ?? .zero
                zoom.setPan(
                    CGSize(width: origin.width + value.translation.width, height: origin.height + value.translation.height),
                    viewport: viewport,
                    imageSize: imageSize
                )
            }
            .onEnded { _ in
                dragOrigin = nil
            }
    }

    @MainActor
    private func load(fitting pixels: CGSize?) async {
        guard let url else { return }
        let remote = await PhotoLoader.isRemote(url)
        guard !Task.isCancelled else { return }
        cloudState = remote ? .downloading : .local
        rendering = true
        let firstFrame: ((NSImage) -> Void)? = image == nil ? { embedded in
            preview = embedded
            image = embedded
        } : nil
        let rendered = await PhotoLoader.image(
            at: url, remote: remote, fitting: pixels, firstFrame: firstFrame
        )
        guard !Task.isCancelled else { return }
        if let rendered {
            if pixels == nil, preview == nil { preview = image }
            image = rendered
        }
        rendering = false
        cloudState = rendered == nil ? .missing : .local
    }
}

struct ViewportPreference: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct ImageSizePreference: PreferenceKey {
    static var defaultValue: CGSize { .zero }
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}
