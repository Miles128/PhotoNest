import SwiftUI
import PhotoNestCore

/// 重复照片的单组卡片：内容完全一致、画面近乎相同、画面相近三层查重结果；
/// 默认保留系统建议那张，其余可勾选隔离；每张都能点「设为保留」切换保留对象。
struct DuplicateGroupCard: View {
    let group: DuplicateGroup
    let index: Int
    let keptID: Int64
    let selected: Set<Int64>
    let onToggle: (Int64) -> Void
    let onSetKept: (Int64) -> Void

    private var keptItem: DuplicateItem {
        group.items.first(where: { $0.id == keptID }) ?? group.best
    }

    /// 当前保留照片之外能回收的体积；用户切换保留张后跟着变。
    private var reclaimableBytes: Int64 {
        let kept = keptItem.id
        return group.items.reduce(Int64(0)) { $0 + ($1.id == kept ? 0 : max(0, $1.asset.fileSize)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("第 \(index) 组")
                    .font(AppFont.callout.weight(.medium))
                Label(group.match.title, systemImage: group.match.symbol)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                Text(reclaimableBytes > 0
                     ? "\(group.items.count) 张 · 可回收 \(Fmt.bytes(reclaimableBytes))"
                     : "\(group.items.count) 张")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Text(keptItem.id == group.best.id
                     ? "建议保留 \(keptItem.asset.fileName)"
                     : "已改为保留 \(keptItem.asset.fileName)")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(group.items) { item in
                        itemCard(item, isKept: item.id == keptItem.id)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func itemCard(_ item: DuplicateItem, isKept: Bool) -> some View {
        let isOn = selected.contains(item.id)
        return Button {
            onToggle(item.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                AssetThumb(asset: item.asset)
                    .frame(width: 132, height: 96)
                    .overlay(alignment: .topTrailing) {
                        if !isKept {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .font(AppFont.headline)
                                .foregroundStyle(isOn ? Color.accentColor : Color.white.opacity(0.92))
                                .shadow(color: .black.opacity(0.35), radius: 2)
                                .padding(6)
                        }
                    }
                Text(item.asset.fileName)
                    .font(AppFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 132, alignment: .leading)
                Text(reasonText(item, isKept: isKept))
                    .font(AppFont.caption2)
                    .foregroundStyle(isKept ? Color.green : Color.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
                Text(item.detail)
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 132, alignment: .leading)
            }
            .padding(7)
            .background(isKept ? Color.green.opacity(0.08) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isKept ? Color.green.opacity(0.6)
                                         : (isOn ? Color.accentColor : Color.clear),
                                  lineWidth: isKept || isOn ? 2 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isKept)
        .overlay(alignment: .topLeading) {
            if isKept {
                Text("保留")
                    .font(AppFont.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green, in: Capsule())
                    .padding(13)
                    .allowsHitTesting(false)
            } else {
                Button {
                    onSetKept(item.id)
                } label: {
                    Text("设为保留")
                        .font(AppFont.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.6), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(13)
                .help("改为保留这张，同组其余照片会改为勾选")
            }
        }
        .help(isKept ? "这一组当前保留这张"
              : "\(reasonText(item, isKept: false))\n\(item.detail)\n\(item.asset.path)")
    }

    private func reasonText(_ item: DuplicateItem, isKept: Bool) -> String {
        if isKept {
            return item.id == group.best.id ? item.reason : "手动选定保留"
        }
        if item.id == group.best.id {
            return "系统原建议保留"
        }
        return item.reason
    }
}
