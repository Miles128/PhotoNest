import SwiftUI
import PhotoNestCore

/// 连拍选优的单组卡片：组内默认保留系统最佳，其余可勾选隔离；每张都能点「设为最佳」切换保留对象。
struct BurstGroupCard: View {
    let group: BurstGroup
    let index: Int
    let keptID: Int64
    let selected: Set<Int64>
    let onToggle: (Int64) -> Void
    let onSetKept: (Int64) -> Void

    private var keptShot: BurstShot {
        group.shots.first(where: { $0.id == keptID }) ?? group.best
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("第 \(index) 组")
                    .font(AppFont.callout.weight(.medium))
                Label("连拍", systemImage: "square.stack.3d.down.right")
                    .font(AppFont.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                Text("\(group.shots.count) 张 · 相隔 \(Int(group.span.rounded())) 秒")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Text(keptShot.id == group.best.id
                     ? "建议保留 \(keptShot.asset.fileName)"
                     : "已改为保留 \(keptShot.asset.fileName)")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(group.shots) { shot in
                        shotCard(shot, isKept: shot.id == keptID)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func shotCard(_ shot: BurstShot, isKept: Bool) -> some View {
        let isOn = selected.contains(shot.id)
        return Button {
            onToggle(shot.id)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                AssetThumb(asset: shot.asset)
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
                Text(shot.asset.fileName)
                    .font(AppFont.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 132, alignment: .leading)
                Text(shot.detail)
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
                Text("最佳")
                    .font(AppFont.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green, in: Capsule())
                    .padding(13)
                    .allowsHitTesting(false)
            } else {
                Button {
                    onSetKept(shot.id)
                } label: {
                    Text("设为最佳")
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
        .help(isKept ? "这一组当前保留这张" : shot.asset.path)
    }
}
