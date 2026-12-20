import SwiftUI
import AppKit
import PhotoNestCore

/// 人脸小头像：人脸裁片由识别阶段缓存在本地，这里只读不重新计算。
struct PersonAvatar: View {
    let faceKey: String?
    var size: CGFloat = 40

    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.tertiary)
                    .padding(size * 0.08)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: faceKey) {
            image = faceKey.flatMap { NSImage(contentsOf: Storage.faceURL(for: $0)) }
        }
    }
}

/// 人物整理面板：自动分组结果、命名、按人物筛照片。
/// 所有特征都来自系统 Vision 模型，只在本地索引里保存。
struct PeopleReviewView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    /// 嵌入其他面板时由外层控制尺寸与关闭（独立弹窗为 false）。
    var embedded = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: embedded ? nil : 560,
               idealWidth: embedded ? nil : 720,
               minHeight: embedded ? nil : 420,
               idealHeight: embedded ? nil : 560)
    }

    private var header: some View {
        HStack {
            if embedded {
                Text(state.faceModelName.map {
                    "人脸模型：\($0)（本机运行，按身份特征分组，头像不上传）。"
                } ?? "未装人脸模型：当前按画面相似分组，容易把人认混；把「图片进、特征向量出」的 Core ML 模型放进 Application Support/PhotoNest/Models 后重新识别即可。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text("人物")
                        .font(AppFont.title3)
                    Text(state.faceModelName.map {
                        "人脸模型：\($0)（本机运行，按身份特征分组，头像不上传）。"
                    } ?? "未装人脸模型：当前按画面相似分组，容易把人认混；把「图片进、特征向量出」的 Core ML 模型放进 Application Support/PhotoNest/Models 后重新识别即可。")
                        .font(AppFont.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if state.isClusteringPeople {
                ProgressView()
                    .controlSize(.small)
                Text("正在整理…")
                    .font(AppFont.caption)
                    .foregroundStyle(.secondary)
            } else {
                if state.facePendingCount > 0 {
                    Button("识别人脸（\(state.facePendingCount) 张待识别）") { state.startFaces() }
                        .disabled(state.isAnalyzing)
                }
                Button("重新整理") { state.clusterPeople() }
                    .disabled(state.isAnalyzing || state.isScanning)
            }
            if !embedded {
                Button("完成") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, embedded ? 14 : 16)
        .padding(.vertical, embedded ? 8 : 16)
    }

    @ViewBuilder
    private var content: some View {
        if state.people.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "person.2.slash")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(.secondary)
                Text(state.facePendingCount > 0
                     ? "先识别照片人脸，再自动整理人物。"
                     : "还没有可以分组的人脸。")
                    .font(AppFont.callout)
                    .foregroundStyle(.secondary)
                if state.facePendingCount > 0 {
                    Button("识别人脸") { state.startFaces() }
                        .disabled(state.isAnalyzing)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)],
                          spacing: 14) {
                    ForEach(state.people) { person in
                        PersonCard(person: person) { name in
                            state.renamePerson(person, to: name)
                        } onSelect: {
                            state.selectPerson(person)
                            dismiss()
                        }
                    }
                }
                .padding(16)
            }
        }
    }
}

private struct PersonCard: View {
    let person: Person
    let onRename: (String) -> Void
    let onSelect: () -> Void

    @State private var name: String

    init(person: Person,
         onRename: @escaping (String) -> Void,
         onSelect: @escaping () -> Void) {
        self.person = person
        self.onRename = onRename
        self.onSelect = onSelect
        _name = State(initialValue: person.name)
    }

    var body: some View {
        VStack(spacing: 8) {
            PersonAvatar(faceKey: person.coverFaceKey, size: 72)
            TextField("点此命名", text: $name)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .onSubmit { commit() }
            Text("\(person.faceCount) 张脸")
                .font(AppFont.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Button("查看照片", action: onSelect)
                .buttonStyle(.link)
                .font(AppFont.caption)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.quaternary.opacity(0.35))
        )
        .onDisappear(perform: commit)
    }

    /// 失焦或关闭面板时提交，避免改了名字没按回车就丢掉。
    private func commit() {
        guard name != person.name else { return }
        onRename(name)
    }
}
