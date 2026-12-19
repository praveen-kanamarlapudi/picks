import PicksCore
import SwiftUI

struct GridView: View {
    @Environment(AppModel.self) private var model

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: model.gridColumns)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(model.photos, id: \.tileID) { photo in
                        tile(photo)
                            .id(photo.tileID)
                    }
                }
                .padding(2)
            }
            .scrollIndicators(.visible)
            .onAppear { scrollToCurrent(proxy) }
            .onChange(of: model.current?.tileID) { _, _ in
                scrollToCurrent(proxy)
            }
            .onChange(of: model.gridColumns) { _, _ in
                scrollToCurrent(proxy)
            }
        }
        .background(Theme.bg)
        .background(AlwaysShowScrollers())
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard let id = model.current?.tileID else { return }
        proxy.scrollTo(id, anchor: .center)
        // LazyVGrid often ignores the first scrollTo until ids are registered.
        DispatchQueue.main.async {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func tile(_ photo: PhotoRecord) -> some View {
        let on = photo.id == model.current?.id
        let starred = model.isShortlisted(photo)
        return Button {
            model.selectPhoto(photo)
            model.showGrid = false
        } label: {
            ZStack(alignment: .topTrailing) {
                ThumbView(
                    url: model.canonicalURL(for: photo),
                    cacheKey: photo.canonicalPath,
                    cacheDir: model.thumbCacheDir,
                    isGrid: true
                )

                if starred {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.black)
                        .padding(3)
                        .background(Theme.gold, in: Circle())
                        .padding(6)
                }
                if model.gridColumns <= 8 {
                    VStack {
                        Spacer()
                        HStack {
                            Text(photo.photoID)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.white) // on photo, keep white
                                .lineLimit(1)
                            Spacer()
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom))
                    }
                }
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(on ? Theme.text : Color.clear, lineWidth: 2))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
    }
}
