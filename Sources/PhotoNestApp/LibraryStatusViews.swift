import SwiftUI
import AppKit
import PhotoNestCore

// MARK: - 空状态

struct WelcomeView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "photo.stack")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text("把照片加进来")
                    .font(AppFont.title3)
                Text("可以选磁盘上的文件夹，也可以直接接入系统照片图库。只读扫描，原图不会被移动、改名或删除。")
                    .font(AppFont.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 8) {
                Button {
                    state.addFolder()
                } label: {
                    Label("选择文件夹", systemImage: "folder.badge.plus")
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)

                Button {
                    Task { await state.addPhotosLibrary() }
                } label: {
                    Label("从照片图库导入", systemImage: "photo.on.rectangle")
                }
                .controlSize(.large)
            }
            .padding(.top, 4)

            Text("支持 \(SupportedMedia.contentTypeDescription)")
                .font(AppFont.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct EmptyLibraryView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        ContentUnavailableView {
            Label(emptyTitle, systemImage: state.search.isEmpty ? "photo" : "magnifyingglass")
        } description: {
            Text(emptyDescription)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyTitle: String {
        if let tag = state.selectedTag { return "「\(tag.name)」下没有照片" }
        if let person = state.selectedPerson {
            return "「\(person.name.isEmpty ? "未命名人物" : person.name)」下没有照片"
        }
        if let album = state.selectedSmartAlbum { return "「\(album.name)」下没有照片" }
        if state.similarAssetIDs != nil { return "没有找到相近的照片" }
        return state.search.isEmpty ? "还没有照片" : "没有匹配的照片"
    }

    private var emptyDescription: String {
        if state.selectedTag != nil {
            return "换一个标签，或者给照片打上这个标签。"
        }
        if state.selectedPerson != nil {
            return "换一个人物，或先在「管理人物」里重新整理。"
        }
        if let album = state.selectedSmartAlbum {
            return "放宽「\(album.name)」的条件，或换一个智能相册。"
        }
        if state.similarAssetIDs != nil {
            return "先在「智能 › 建立相似索引」把整库跑一遍，再试一次。"
        }
        return state.search.isEmpty
            ? "重新扫描一下，或者换一个文件夹。"
            : "试试换个关键词，搜索会匹配文件名、路径、相机和镜头。"
    }
}

// MARK: - 细进度线

/// 顶部细进度线：视觉上只有 2pt，悬停展开进度胶囊和可选的停止按钮，不挤压网格。
struct ProgressHairline: View {
    let title: String
    let detail: String
    let fraction: Double
    var tint: Color = .accentColor
    var onStop: (() -> Void)?

    @State private var isHovering = false

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.06))
                    Rectangle()
                        .fill(tint)
                        .frame(width: max(2, geo.size.width * min(1, max(0, fraction))))
                }
            }
            .frame(height: 2)
            Color.clear.frame(height: 6)
        }
        .frame(height: 8)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .overlay(alignment: .top) {
            if isHovering {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if let onStop {
                        Button("停止", action: onStop)
                            .buttonStyle(.borderless)
                            .font(.system(size: 12))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .fixedSize()
                .offset(y: 8)
                .transition(.opacity)
            }
        }
        .zIndex(5)
        .help("\(title) · \(detail)")
        .animation(.easeInOut(duration: 0.12), value: isHovering)
    }
}
