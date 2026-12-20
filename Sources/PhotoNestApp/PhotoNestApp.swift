import SwiftUI
import AppKit
import PhotoNestCore

@main
struct PhotoNestApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var state = AppState()

    var body: some Scene {
        WindowGroup("PhotoNest") {
            RootView()
                .environment(state)
                .frame(minWidth: 900, idealWidth: 1280,
                       minHeight: 620, idealHeight: 820)
        }
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .newItem) {
                Button("添加文件夹…") { state.addFolder() }
                    .keyboardShortcut("o")
                Button("从照片图库导入…") {
                    Task { await state.addPhotosLibrary() }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("重新扫描") { state.startScan() }
                    .keyboardShortcut("r")
                    .disabled(state.isScanning)
                Button(state.basicPendingTotal > 0
                       ? "补齐智能分析（\(state.basicPendingTotal) 张待处理）"
                       : "补齐智能分析") { state.startBasicAnalysis() }
                    .keyboardShortcut("a", modifiers: [.command, .option])
                    .disabled(state.isAnalyzing || state.isScanning || state.basicPendingTotal == 0)
                Button("生成画面描述") { state.startCaptionGeneration() }
                    .disabled(state.isAnalyzing || state.isScanning || state.captionPendingCount == 0)
                Divider()
                Button("清理中心…") { state.openCleanup() }
                    .keyboardShortcut("d", modifiers: [.command, .option])
                    .disabled(state.isScanning)
                Button("整理人物…") { state.isPeopleManagerPresented = true }
                    .keyboardShortcut("u", modifiers: [.command, .option])
                    .disabled(state.isScanning)
                Button("截图…") { state.organizeTab = .screenshots }
                    .keyboardShortcut("s", modifiers: [.command, .option])
                    .disabled(state.isScanning)
                Button("快速审片…") { state.organizeTab = .culling }
                    .keyboardShortcut("l", modifiers: [.command, .option])
                    .disabled(state.visibleAssets.isEmpty)
                Divider()
                Button("优化选中照片…") { state.openBatchEdit(.beautify) }
                    .keyboardShortcut("b", modifiers: [.command, .option])
                    .disabled(state.selection.isEmpty)
                Button("导出编辑副本…") { state.exportSelectedEdits(format: .heic) }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(state.selection.isEmpty)
                Divider()
                if state.assistantConfigured {
                    Button("问照片库…") { state.isAssistantPresented = true }
                        .disabled(state.isScanning || state.assets.isEmpty)
                }
                Button("设置…") {
                    state.settingsSection = .assistant
                    state.isSettingsPresented = true
                }
                .keyboardShortcut(",", modifiers: .command)
                Divider()
                Button("删除选中…") { Task { await state.deleteSelection() } }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(state.selection.isEmpty)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 用 `swift run` 启动时没有 app bundle，不设置就会变成后台进程。
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // 首次启动给一个够宽的默认尺寸，之后交给系统记住用户自己调整的大小。
        let flag = "photonest.didSetInitialWindowSize"
        if !UserDefaults.standard.bool(forKey: flag) {
            UserDefaults.standard.set(true, forKey: flag)
            DispatchQueue.main.async {
                guard let window = NSApp.windows.first else { return }
                window.setContentSize(NSSize(width: 1260, height: 820))
                window.center()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
