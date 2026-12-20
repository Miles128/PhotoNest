import SwiftUI
import AppKit
import PhotoNestCore

/// 界面统一字号：最小字号（caption2）放大 3pt，其余放大 1–2pt。
enum AppFont {
    static let caption2 = Font.system(size: 14)
    static let caption = Font.system(size: 14)
    static let callout = Font.system(size: 15)
    static let body = Font.system(size: 15)
    static let headline = Font.system(size: 15, weight: .semibold)
    static let title3 = Font.system(size: 17, weight: .semibold)
}

/// 标签颜色键 → SwiftUI 颜色。
func tagColor(_ key: String) -> Color {
    switch key {
    case "blue": return .blue
    case "green": return .green
    case "orange": return .orange
    case "pink": return .pink
    case "purple": return .purple
    case "teal": return .teal
    case "indigo": return .indigo
    case "red": return .red
    case "yellow": return .yellow
    default: return .gray
    }
}

struct TagChip: View {
    let tag: PhotoTag

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(tagColor(tag.color))
                .frame(width: 6, height: 6)
            Text(tag.name)
                .font(AppFont.caption)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(tagColor(tag.color).opacity(0.15), in: Capsule())
    }
}

/// 网格、检查器和审片面板共用的缩略图：有编辑配方时走编辑预览，否则走缩略图缓存。
struct AssetThumbnail<Placeholder: View>: View {
    let asset: PhotoAsset
    let recipe: EditRecipe?
    let maxPixel: Int
    let contentMode: ContentMode
    let placeholder: Placeholder

    @State private var image: NSImage?

    init(asset: PhotoAsset,
         recipe: EditRecipe? = nil,
         maxPixel: Int = 512,
         contentMode: ContentMode = .fill,
         @ViewBuilder placeholder: () -> Placeholder) {
        self.asset = asset
        self.recipe = recipe
        self.maxPixel = maxPixel
        self.contentMode = contentMode
        self.placeholder = placeholder()
    }

    private var taskKey: String {
        "\(asset.thumbKey)-\(recipe?.stableKey ?? "none")-\(maxPixel)"
    }

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder
            }
        }
        .task(id: taskKey) {
            var loaded: NSImage?
            if let recipe {
                loaded = await EditPreviewCache.shared.load(asset: asset, recipe: recipe, maxPixel: maxPixel)
            } else if let cached = ThumbnailCache.shared.cached(asset.thumbKey) {
                loaded = cached
            } else {
                loaded = await ThumbnailCache.shared.load(asset)
            }
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }
}

extension AssetThumbnail where Placeholder == EmptyView {
    init(asset: PhotoAsset,
         recipe: EditRecipe? = nil,
         maxPixel: Int = 512,
         contentMode: ContentMode = .fill) {
        self.init(asset: asset,
                  recipe: recipe,
                  maxPixel: maxPixel,
                  contentMode: contentMode) { EmptyView() }
    }
}
