import SwiftUI
import AppKit
import Combine
import FinderSync
import QuartzCore

// MARK: - 调试日志

/// 仅 Debug 构建生效，写入 `/tmp/threxo-app.log`。
/// Release 下为 no-op，参数也不会被求值。
func appDbg(_ message: @autoclosure () -> String) {
    #if DEBUG
    let line = "[\(Date().timeIntervalSince1970)] \(message())\n"
    guard let data = line.data(using: .utf8) else { return }
    let path = "/tmp/threxo-app.log"
    if let handle = FileHandle(forWritingAtPath: path) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: URL(fileURLWithPath: path))
    }
    #endif
}

// MARK: - 应用入口

extension Notification.Name {
    /// 菜单「查找 ⌘F」→ 主窗口搜索框聚焦。
    static let threxoFocusSearch = Notification.Name("threxo.focusSearch")
}

/// 主窗口刻意不写成 SwiftUI 的 `WindowGroup`：`WindowGroup` 在 App 启动时
/// 必然建窗，而访达右键走的是**静默任务**——不该为了解一个压缩包把主界面弹出来。
/// 改成「零窗口启动 + 按需创建 NSWindow」之后：
///   · 右键解压/压缩不建主窗口，只弹一枚进度浮层，任务结束自动收起；
///   · 双击归档、点 Dock 图标、菜单命令需要界面时才建窗。
@main struct ThrexoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    init() {
        appDbg("ThrexoApp.init")
        // 访达扩展监视目录不放在启动关键路径：等主窗口出现后再同步给 pkd。
    }

    var body: some Scene {
        // `Settings` 只为满足「App 必须声明至少一个 Scene」，内容留空。
        // 真正的设置窗口由 `SettingsWindowController` 按需创建，尺寸和侧边栏才由我们说了算。
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button(L("设置…")) {
                        SettingsWindowController.shared.show()
                    }
                    .keyboardShortcut(",")
                }

                CommandGroup(replacing: .appInfo) {
                    Button(L("关于千梭")) {
                        AboutWindowController.shared.show()
                    }
                    Divider()
                    Button(L("检查更新…")) {
                        UpdateManager.shared.checkForUpdates()
                    }
                }

                CommandGroup(replacing: .newItem) {
                    Button("打开归档…") {
                        MainWindowController.shared.show()
                        model.openArchive()
                    }
                    .keyboardShortcut("o")

                    Button("压缩…") {
                        MainWindowController.shared.show()
                        ComposeArchiveState.shared.activate()
                    }
                    .keyboardShortcut("n")

                    Divider()

                    Button("解压") {
                        MainWindowController.shared.show()
                        model.extractAll()
                    }
                    .keyboardShortcut("e")
                    .disabled(model.isBusy || model.entries.isEmpty || model.hasSelection)

                    Button(String(format: L("解压所选 %d 项"), model.selection.count)) {
                        MainWindowController.shared.show()
                        model.extractSelected()
                    }
                    .keyboardShortcut("e")
                    .disabled(model.isBusy || !model.hasSelection)

                    Button("解压到…") {
                        MainWindowController.shared.show()
                        model.extractAllChoosingDestination()
                    }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(model.isBusy || model.entries.isEmpty)

                    Divider()

                    Button("重命名…") {
                        if let path = model.selection.first { model.renameEntry(path) }
                    }
                    .keyboardShortcut("r", modifiers: [.command])
                    .disabled(model.selection.count != 1 || !model.canEditCurrentArchive)

                    Button("从归档中删除") { model.deleteEntries(Array(model.selection)) }
                    .keyboardShortcut(.delete, modifiers: [.command])
                    .disabled(!model.hasSelection || !model.canEditCurrentArchive)

                    Divider()

                    Button("查找") {
                        MainWindowController.shared.show()
                        // 搜索框在 ContentView 里，用通知让它把自己切成第一响应者，
                        // 免得为了一个快捷键把 BrowserState 提升成全局单例。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            NotificationCenter.default.post(name: .threxoFocusSearch, object: nil)
                        }
                    }
                    .keyboardShortcut("f")
                    .disabled(model.archiveURL == nil)
                }

                // 嵌套压缩包：⌘↑ 退回外层，和访达的「上层文件夹」一个语义。
                CommandGroup(after: .newItem) {
                    Divider()
                    Button(L("返回外层压缩包")) {
                        model.closeNestedArchive()
                    }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!model.isNestedArchive)

                    Divider()
                    Button(L("切换 Mini 窗口")) {
                        MainWindowController.shared.togglePresentation()
                    }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                    .disabled(model.archiveURL == nil)
                }
            }
    }
}

// MARK: - AppDelegate

/// 系统级入口：URL Scheme（访达右键）、文件打开、Dock 图标点击。
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// SwiftUI 的 `@NSApplicationDelegateAdaptor` 会自己持有一份实例，
    /// `NSApp.delegate` 未必能稳定取到，所以在这里留一个明确入口。
    private(set) static var shared: AppDelegate?

    /// 本次启动是否有静默任务接手。用来判断「还要不要在主窗口里给用户看东西」。
    private var jobStarted = false
    private var headlessJobs = 0
    private var keyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        appDbg("willFinishLaunching")
        if let event = NSAppleEventManager.shared().currentAppleEvent {
            appDbg("currentAppleEvent class=\(event.eventClass) id=\(event.eventID)")
        }
        installURLEventHandler()
        installOpenDocumentsHandler()
        NSApp.servicesProvider = self
    }

    /// 系统「服务」菜单里的「用千梭浏览」：按默认浏览方式打开归档查看内容。
    @objc func browseArchive(
        _ pasteboard: NSPasteboard,
        userData: String,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let urls = (pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
        guard let archive = urls.first(where: { AppModel.isArchiveURL($0) }) else {
            error.pointee = L("请选择一个压缩包") as NSString
            return
        }
        jobStarted = true
        MainWindowController.shared.retractIfEmpty()
        DispatchQueue.main.async {
            AppModel.shared.browseArchive(archive)
        }
    }

    #if DEBUG
    /// 仅调试：用 `THREXO_FILEBOX_DEMO=show|summary|quick|workspace` 启动，真实弹出面板做冒烟测试。
    private func runFileBoxDemo(_ mode: String) {
        let env = ProcessInfo.processInfo.environment
        let raw = env["THREXO_FILEBOX_PATHS"]
            ?? "/tmp/fb-samples/紧急|/tmp/fb-samples/报价单.pdf|/tmp/fb-samples/归档.zip"
        let urls = raw.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        let box = FileBoxModel.shared
        box.add(urls)
        appDbg("filebox.demo mode=\(mode) count=\(box.items.count)")
        FileBoxController.shared.showPanel()
        switch mode {
        case "summary":
            box.isSummaryMode = true
        case "toggleLive":
            // 真实走 NSButton performClick，验证点击后视图是否实时刷新。
            // 置顶让面板在测试期间保持可见，不被外部点击收起。
            box.isPinned = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                let before = FileBoxController.shared.debugPanelFrame
                let clicked = FileBoxController.shared.debugClickSummaryButton()
                appDbg("filebox.demo toggleLive clicked=\(clicked) summary=\(FileBoxModel.shared.isSummaryMode) before=\(before)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                appDbg("filebox.demo toggleLive after1 summary=\(FileBoxModel.shared.isSummaryMode) frame=\(FileBoxController.shared.debugPanelFrame)")
                FileBoxController.shared.debugSnapshotPanel(to: "/tmp/fb-toggle-live.png")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                let clicked = FileBoxController.shared.debugClickSummaryButton()
                appDbg("filebox.demo toggleLive second clicked=\(clicked) summary=\(FileBoxModel.shared.isSummaryMode)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                appDbg("filebox.demo toggleLive after2 summary=\(FileBoxModel.shared.isSummaryMode) frame=\(FileBoxController.shared.debugPanelFrame)")
                FileBoxController.shared.debugSnapshotPanel(to: "/tmp/fb-toggle-live-back.png")
            }
        case "quick":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                FileBoxController.shared.quickCompress()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                appDbg("filebox.demo quick items=\(FileBoxModel.shared.items.map(\.url.lastPathComponent))")
            }
        case "organize":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                FileBoxController.shared.organizeIntoDesktopFolder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                appDbg("filebox.demo organize items=\(FileBoxModel.shared.items.map(\.url.lastPathComponent)) organizing=\(FileBoxModel.shared.isOrganizing)")
            }
        case "workspace":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                FileBoxController.shared.putIntoWorkspace()
            }
        case "fan":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                FileBoxModel.shared.expandQuickActions()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                appDbg("filebox.demo fan expanded=\(FileBoxModel.shared.quickExpanded)")
                FileBoxModel.shared.collapseQuickActionsNow()
            }
        case "closeWindow":
            MainWindowController.shared.show()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                MainWindowController.shared.close()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                appDbg("filebox.demo policy=\(NSApp.activationPolicy().rawValue) mainVisible=\(MainWindowController.shared.isVisible)")
            }
        case "workspaceClose":
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                FileBoxController.shared.putIntoWorkspace()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                let compose = ComposeArchiveState.shared
                compose.requestClose(closeWindow: false)
                appDbg("filebox.demo confirm pending=\(compose.pendingClose) draft=\(compose.draftName)")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
                let compose = ComposeArchiveState.shared
                appDbg("filebox.demo beforeDiscard pending=\(compose.pendingClose) box=\(FileBoxModel.shared.items.count)")
                compose.discardBeforeClose()
                appDbg("filebox.demo afterDiscard active=\(compose.isActive) box=\(FileBoxModel.shared.items.count)")
            }
        default:
            break
        }
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        appDbg("didFinishLaunching")
        // Finder 扩展必须由容器 App 设置监视目录，pkd 才会真正激活扩展。
        // 放到启动收尾后执行，避免开机/点击启动时在这里等 pkd。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            SettingsStore.applyFinderDirectories(SettingsStore.shared.finderMenuOnExternalVolumes)
        }
        // SwiftUI 自身也会注册 URL 事件处理器，这里再装一次确保是我们接。
        installURLEventHandler()
        // 通知必须在「启动完成」之后再申请授权：更早访问 UNUserNotificationCenter
        // 会拿到异常状态（实测直接判成 denied，之后再也弹不出授权框）。
        Notifier.shared.prepare()

        // 外观设置在建第一个窗口之前落地，避免先出浅色再跳深色的闪动。
        SettingsStore.shared.applyAppearance()

        // 菜单栏常驻文件盒入口：点击或拖拽文件到图标附近自动弹出收集面板。
        FileBoxController.shared.install()

        // 底栏写了「空格」「⏎」，就真的让它们能用：预览 / 全部解压。
        installQuickKeys()

        #if DEBUG
        // 仅调试：离屏渲染「千梭文件盒」设置页，核对滑杆 / 色板 / 预览布局。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_SETTINGS_FILEBOX"] {
            let env = ProcessInfo.processInfo.environment
            if env["THREXO_RENDER_APPEARANCE"] == "dark" {
                NSApp.appearance = NSAppearance(named: .darkAqua)
            } else if env["THREXO_RENDER_APPEARANCE"] == "light" {
                NSApp.appearance = NSAppearance(named: .aqua)
            }
            if let raw = env["THREXO_RENDER_FILEBOX_ACCENT"],
               let accent = SettingsStore.FileBoxAccent(rawValue: raw) {
                SettingsStore.shared.fileBoxAccent = accent
            }
            if let raw = env["THREXO_RENDER_FILEBOX_INTENSITY"], let value = Double(raw) {
                SettingsStore.shared.fileBoxColorIntensity = value
            }
            let size = CGSize(width: 900, height: 680)
            let view = SettingsRootView(initialPage: .fileBox)
                .background(Color(nsColor: .windowBackgroundColor))
                .frame(width: size.width, height: size.height)
            snapshotView(view, size: size, to: out)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：真实弹出文件盒面板，便于截图与冒烟测试（show / summary / quick / workspace）。
        if let demo = ProcessInfo.processInfo.environment["THREXO_FILEBOX_DEMO"] {
            jobStarted = true
            runFileBoxDemo(demo)
        }

        // 仅调试：离屏渲染创建页的未保存修改确认卡片。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_COMPOSE_CONFIRM"] {
            let env = ProcessInfo.processInfo.environment
            if env["THREXO_RENDER_APPEARANCE"] == "dark" {
                NSApp.appearance = NSAppearance(named: .darkAqua)
            }
            let raw = env["THREXO_RENDER_FILEBOX_PATHS"]
                ?? "/tmp/fb-samples/紧急|/tmp/fb-samples/报价单.pdf|/tmp/fb-samples/归档.zip"
            let urls = raw.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            let compose = ComposeArchiveState.shared
            compose.activate(sources: urls, fromFileBox: true)
            compose.requestClose(closeWindow: false)
            let size = CGSize(width: 940, height: 620)
            let view = ContentView()
                .environmentObject(AppModel.shared)
                .background(Color(nsColor: .windowBackgroundColor))
                .frame(width: size.width, height: size.height)
            snapshotView(view, size: size, to: out)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：把文件盒面板离屏渲染成 PNG 后退出，核对空态 / 堆叠 / 汇总 / 扇形快速操作。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_FILEBOX"] {
            renderFileBoxPreview(to: out)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：把压缩向导离屏渲染成 PNG 后退出，便于无界面环境下核对布局。
        if let path = ProcessInfo.processInfo.environment["THREXO_RENDER_WIZARD"] {
            renderWizardPreview(to: path)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：把统一进度弹窗离屏渲染成 PNG，核对压缩 / 解压两种文案与深浅色。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_PROGRESS"] {
            renderProgressPreview(to: out)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：核对「处理器使用」卡片的本机核心数文案与默认档。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_CORES"] {
            renderCoresPreview(to: out)
            NSApp.terminate(nil)
            return
        }

        // 仅调试：打开一个归档，把主窗口（含列表 / 图标 / 分栏 / 详情）快照成 PNG。
        // 锁屏环境下 screencapture 只能拍到锁屏界面，这条路是唯一能看到真实控件布局的方式。
        if let out = ProcessInfo.processInfo.environment["THREXO_RENDER_BROWSER"] {
            let env = ProcessInfo.processInfo.environment
            let archive = env["THREXO_RENDER_ARCHIVE"].map { URL(fileURLWithPath: $0) }
            let mode = env["THREXO_RENDER_MODE"].flatMap(SettingsStore.BrowseMode.init(rawValue:))
            renderBrowserPreview(archive: archive, mode: mode, to: out)
            NSApp.terminate(nil)
            return
        }
        #endif

        // 启动窗口不再人为等待：LaunchServices 的 URL / 文件事件实测在
        // didFinishLaunching 前就已经送达（jobStarted 已置位），这里直接建窗，
        // 把「点击到看见主界面」压到最短。极端情况下更晚到达的事件仍由
        // `retractIfEmpty()` 把还没给用户看过的空窗收回去。
        if !jobStarted, !Notifier.shared.launchedFromNotification {
            appDbg("present startup window")
            // 首次启动先走设置向导；静默任务（右键 / URL 事件）不受影响，
            // 因为它们在上面已经被 jobStarted 挡掉了。
            if !OnboardingWindowController.isCompleted {
                OnboardingWindowController.shared.show()
            } else {
                MainWindowController.shared.show(auto: true)
            }
        } else {
            appDbg("skip startup window jobStarted=\(jobStarted) notif=\(Notifier.shared.launchedFromNotification)")
        }

        // 自动检查更新：只正常启动时跑，静默任务、通知唤起与首次向导期间都不打扰。
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self, !self.jobStarted, self.headlessJobs == 0 else { return }
            guard OnboardingWindowController.isCompleted else { return }
            guard !Notifier.shared.launchedFromNotification else { return }
            Task { @MainActor in
                UpdateManager.shared.autoCheckIfNeeded()
            }
        }
    }

    private func installURLEventHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    /// 接管「用千梭打开」和双击归档。
    ///
    /// 只实现 `application(_:openFiles:)` 不够：App 的 Scene 里没有 WindowGroup，
    /// SwiftUI 的 delegate adaptor 不会把 odoc 事件转下来（实测连方法都不进），
    /// 表现就是双击归档毫无反应。这里跟 URL 事件一样自己注册处理器。
    private func installOpenDocumentsHandler() {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenDocumentsEvent(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenDocuments)
        )
    }

    @objc private func handleOpenDocumentsEvent(
        _ event: NSAppleEventDescriptor,
        withReply reply: NSAppleEventDescriptor
    ) {
        guard let list = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return }

        var urls: [URL] = []
        let count = list.numberOfItems
        if count > 0 {
            for index in 1...count {
                if let url = Self.url(from: list.atIndex(index)) {
                    urls.append(url)
                }
            }
        } else if let url = Self.url(from: list) {
            urls.append(url)
        }
        appDbg("openDocuments count=\(urls.count)")

        guard !urls.isEmpty else { return }
        handleOpenedURLs(urls)
    }

    /// 访达双击 / 打开方式 —— 和 ArcZip 一样的策略：
    ///   · 开了「双击时快速解压」且没按 Shift → 静默解压到当前文件夹，跳过浏览；
    ///   · 按住 Shift，或关闭了快速解压 → 按「默认浏览方式」打开 Mini / 完整窗口。
    private func handleOpenedURLs(_ urls: [URL]) {
        let archives = urls.filter { AppModel.isArchiveURL($0) }
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)
        let quickExtract = SettingsStore.shared.quickExtractOnDoubleClick
            && !shiftHeld
            && !archives.isEmpty
            && archives.count == urls.count
        appDbg("handleOpenedURLs count=\(urls.count) archives=\(archives.count) shift=\(shiftHeld) quick=\(quickExtract)")

        jobStarted = true
        MainWindowController.shared.retractIfEmpty()
        if quickExtract {
            DispatchQueue.main.async {
                AppModel.shared.extractAutomatically(archives, revealResult: true)
            }
            return
        }
        showMainWindow(forOpening: urls)
        DispatchQueue.main.async {
            AppModel.shared.receiveOpenFiles(urls)
        }
    }

    /// odoc 里的文件描述符给的是 `file:///…` 形式的 URL 字符串，不是 POSIX 路径。
    /// 直接当成路径会拼出 `/file:///…` 这种不存在的名字（实测读到 errno=2）。
    private static func url(from descriptor: NSAppleEventDescriptor?) -> URL? {
        guard let value = descriptor?.stringValue, !value.isEmpty else { return nil }
        if value.lowercased().hasPrefix("file:"), let url = URL(string: value), url.isFileURL {
            return url
        }
        return URL(fileURLWithPath: value)
    }

    private func showMainWindow() {
        MainWindowController.shared.show()
    }

    /// 从访达打开归档时，按「默认浏览方式」决定首次用 Mini 还是完整窗口。
    private func showMainWindow(forOpening urls: [URL]) {
        let opensArchive = urls.contains { AppModel.isArchiveURL($0) }
        let mode: WindowPresentation = (opensArchive && SettingsStore.shared.miniDefaultOpen) ? .mini : .full
        MainWindowController.shared.show(presentation: mode)
    }

    /// 外部原因（点击通知）把 App 拉起来时调用：不要自动建窗，只做它该做的事。
    func suppressAutoWindow() {
        jobStarted = true
        MainWindowController.shared.retractIfEmpty()
    }

    /// 主窗口 / 设置等界面都关掉后回到「纯菜单栏」形态：从 Dock 和 ⌘Tab 里隐藏，
    /// 只保留菜单栏文件盒图标；下次从文件盒 logo 或 Dock 重新打开主窗口时再切回 regular。
    func switchToAccessoryIfPossible() {
        DispatchQueue.main.async {
            guard NSApp.activationPolicy() == .regular else { return }
            guard !MainWindowController.shared.isVisible else { return }
            guard !SettingsWindowController.shared.isVisible else { return }
            guard !AboutWindowController.shared.isVisible else { return }
            guard !OnboardingWindowController.shared.isVisible else { return }
            appDbg("activationPolicy -> accessory")
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: URL Scheme（threxo://extract|compress?path=…）

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        appDbg("getURL event")
        guard let raw = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: raw) else { return }
        appDbg("getURL url=\(raw)")

        jobStarted = true
        // 万一主窗口已经被启动流程建出来，收回去——右键任务不该弹窗。
        MainWindowController.shared.retractIfEmpty()
        DispatchQueue.main.async {
            AppModel.shared.handleIncomingURL(url)
        }
    }

    // MARK: 快捷键

    /// 只在主窗口里、且焦点不在文本输入时生效。
    /// 用本地监听而不是 `keyboardShortcut`：后者会抢走搜索框里的空格和回车。
    private func installQuickKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let window = MainWindowController.shared.shortcutWindow,
                  window.isKeyWindow, window.attachedSheet == nil else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.isEmpty else { return event }
            // 正在输入文字：空格是空格，回车是回车。
            if let responder = window.firstResponder,
               responder is NSTextView || responder is NSTextField {
                return event
            }

            let model = AppModel.shared
            switch event.keyCode {
            case 49:    // 空格
                guard model.canPreviewSelection else { return event }
                model.previewCurrent()
                return nil
            case 36, 76: // 回车 / 小键盘回车
                guard !ComposeArchiveState.shared.isActive,
                      model.archiveURL != nil, !model.entries.isEmpty,
                      !model.isBusy else { return event }
                model.extractAll()
                return nil
            default:
                return event
            }
        }
    }

    // MARK: 文件打开

    /// 双击归档 / 拖到 Dock 图标 / Finder「打开方式」。
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        handleOpenedURLs(urls)
        sender.reply(toOpenOrPrint: .success)
    }

    /// 点 Dock 图标、在 Finder 里再次打开已运行的 App。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    // MARK: 静默任务生命周期

    /// 进入静默模式：不建主窗口、不抢焦点；进度走统一浮层，菜单栏保留兜底入口。
    /// - Returns: 是否真的按静默方式跑（主窗口已可见时返回 false，任务进度就显示在窗口里）。
    ///
    /// 刻意**不**切 `activationPolicy(.accessory)`：切成后台程序之后系统既不会弹
    /// 「允许通知」的授权横幅，也会把完成通知静默丢弃（实测横幅完全不出现）。
    /// 代价只是任务那几秒内 Dock 里有个图标，比"做完没任何反馈"划算得多。
    @discardableResult
    func beginHeadlessJob() -> Bool {
        guard !MainWindowController.shared.isVisible else { return false }
        headlessJobs += 1
        appDbg("beginHeadlessJob hasShown=\(MainWindowController.shared.hasShown)")
        JobHUD.shared.show(for: AppModel.shared)
        return true
    }

    /// 静默任务收尾。纯静默启动的（从没给过界面）直接退出，不在后台留进程。
    func endHeadlessJob() {
        headlessJobs = max(0, headlessJobs - 1)
        guard headlessJobs == 0 else { return }

        appDbg("endHeadlessJob")
        JobHUD.shared.hide(after: 1.2)
        // 收尾要等两件事：菜单栏进度消失、结果通知送达通知中心。
        // 通知是异步提交给 usernoted 的，进程退得太快会把还没有窗口的横幅一起带走。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            guard let self, self.headlessJobs == 0 else { return }
            guard !MainWindowController.shared.isVisible else { return }
            guard !AboutWindowController.shared.isVisible else { return }
            guard !SettingsWindowController.shared.isVisible else { return }
            // 向导窗口开着时不能退出，否则一次右键任务会把设置流程整个关掉。
            guard !OnboardingWindowController.shared.isVisible else { return }
            guard !MainWindowController.shared.hasShown else { return }
            appDbg("terminate after headless job")
            NSApp.terminate(nil)
        }
    }
}

// MARK: - 离屏快照（仅调试）

#if DEBUG
/// 把 SwiftUI 视图挂到一个离屏窗口里，再把它画进位图。
/// `ImageRenderer` 不渲染 `List` / `ScrollView` 的内容，只能走 AppKit 的 `cacheDisplay`。
@MainActor
func snapshotView<V: View>(_ view: V, size: CGSize, to path: String) {
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(origin: .zero, size: size)

    let window = NSWindow(
        contentRect: hosting.frame,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.contentView = hosting
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.orderFrontRegardless()

    hosting.layoutSubtreeIfNeeded()
    // 给 NSTableView 一点时间装载行、异步解压缩略图。
    let deadline = Date().addingTimeInterval(1.2)
    while Date() < deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    hosting.layoutSubtreeIfNeeded()
    hosting.displayIfNeeded()

    if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
    window.orderOut(nil)
}

@MainActor
func renderFileBoxPreview(to path: String) {
    let env = ProcessInfo.processInfo.environment
    if env["THREXO_RENDER_APPEARANCE"] == "dark" {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    } else if env["THREXO_RENDER_APPEARANCE"] == "light" {
        NSApp.appearance = NSAppearance(named: .aqua)
    }
    let box = FileBoxModel.shared
    if let raw = env["THREXO_RENDER_FILEBOX_PATHS"] {
        let paths = raw.split(separator: "|").map(String.init)
        box.add(paths.map { URL(fileURLWithPath: $0) })
    }
    let mode = env["THREXO_RENDER_FILEBOX_MODE"] ?? ""
    switch mode {
    case "summary": box.isSummaryMode = true
    case "pinned": box.isPinned = true
    case "folder":
        box.isSummaryMode = true
        if let dir = env["THREXO_RENDER_FILEBOX_FOLDER"]
            ?? box.items.first(where: { $0.isDirectory })?.url.path {
            box.enterFolder(URL(fileURLWithPath: dir))
        }
    default: break
    }
    let tall = box.isTallView
    let size: CGSize
    let renderView: AnyView
    if mode == "quick" {
        size = CGSize(
            width: FileBoxMetrics.fanWindowWidth,
            height: FileBoxMetrics.fanWindowHeight(tall: tall)
        )
        renderView = AnyView(
            FileBoxQuickFanView(model: box)
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .underPageBackgroundColor))
        )
    } else {
        size = CGSize(
            width: FileBoxMetrics.windowWidth,
            height: FileBoxMetrics.windowHeight(tall: tall)
        )
        renderView = AnyView(
            FileBoxView(model: box)
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .underPageBackgroundColor))
        )
    }
    snapshotView(renderView, size: size, to: path)
}

@MainActor
func renderProgressPreview(to path: String) {
    let env = ProcessInfo.processInfo.environment
    // 仅调试：可指定浅色 / 深色外观，核对两套主题下的卡片与文字对比。
    if env["THREXO_PROGRESS_APPEARANCE"] == "light" {
        NSApp.appearance = NSAppearance(named: .aqua)
    } else if env["THREXO_PROGRESS_APPEARANCE"] == "dark" {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    }
    let kind: TaskProgressKind = env["THREXO_PROGRESS_KIND"] == "extract" ? .extract : .compress
    let percent = Int(env["THREXO_PROGRESS_PERCENT"] ?? "") ?? 58
    let total = Int64(env["THREXO_PROGRESS_TOTAL"] ?? "") ?? 568_720_000
    let name = env["THREXO_PROGRESS_NAME"] ?? "SP-AMR-CUSTOM_V08-beta1.zip"
    let state = TaskProgressState(kind: kind, fileName: name,
                                  totalBytes: total, percent: percent,
                                  phase: kind.title)
    let view = TaskProgressView(state: state, onCancel: {})
        .background(Color(nsColor: .windowBackgroundColor))
    let size = CGSize(width: TaskProgressView.cardWidth + 56,
                      height: TaskProgressView.cardHeight + 56)
    snapshotView(view, size: size, to: path)
}

@MainActor
func renderBrowserPreview(archive: URL?, mode: SettingsStore.BrowseMode?, to path: String) {
    let model = AppModel.shared
    let env = ProcessInfo.processInfo.environment
    // 尺寸可指定，用来离屏核对「窗口缩小后会不会遮挡」这类布局问题。
    let width = CGFloat(Double(env["THREXO_RENDER_WIDTH"] ?? "") ?? 1060)
    let height = CGFloat(Double(env["THREXO_RENDER_HEIGHT"] ?? "") ?? 660)
    let size = CGSize(width: width, height: height)

    if env["THREXO_RENDER_COMPOSE"] == "1" {
        var sources: [URL] = []
        for name in ["界面截图-长名字测试版本.png", "原型参考.png", "素材夹"] {
            let url = URL(fileURLWithPath: "/tmp/compose-test/" + name)
            if FileManager.default.fileExists(atPath: url.path) { sources.append(url) }
        }
        ComposeArchiveState.shared.activate(sources: sources)
    } else {
        if let archive { model.debugLoadAndWait(archive) }
        if let mode { SettingsStore.shared.browseMode = mode }
        if let raw = env["THREXO_RENDER_PRESENTATION"], let presentation = WindowPresentation(rawValue: raw) {
            WindowPresentationStore.shared.mode = presentation
        }
        if let raw = env["THREXO_RENDER_MINI_MODE"], let mode = SettingsStore.BrowseMode(rawValue: raw) {
            SettingsStore.shared.miniBrowseMode = mode
        }
        if let query = env["THREXO_RENDER_SEARCH"] { model.searchText = query }
        if let raw = env["THREXO_RENDER_SORT"], let key = ArchiveSortKey(rawValue: raw) { model.sortKey = key }
        if let selected = env["THREXO_RENDER_SELECT"] { model.selection = [selected] }
    }

    if env["THREXO_RENDER_APPEARANCE"] == "dark" {
        NSApp.appearance = NSAppearance(named: .darkAqua)
    } else if env["THREXO_RENDER_APPEARANCE"] == "light" {
        NSApp.appearance = NSAppearance(named: .aqua)
    }

    let view = ContentView()
        .environmentObject(model)
        // 离屏窗口是 borderless，不给一层窗口底色会拍出「白底 + 深色列表」的假象。
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: size.width, height: size.height)
    snapshotView(view, size: size, to: path)
}
#endif

// MARK: - 主窗口
/// 按需创建的单窗口控制器。窗口只在这里出现，`App` 的 Scene 里没有窗口。
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    /// 同一个窗口对象的三种舞台：固定大小的欢迎页、可缩放的完整浏览窗口、Mini 窗口。
    private enum Stage: Equatable {
        case home
        case full
        case mini
    }

    private let homeFrameName = "ThrexoHomeWindow"
    private let fullFrameName = "ThrexoMainWindow"
    private let miniFrameName = "ThrexoMiniWindow"
    private let homeWindowSize = NSSize(width: 561, height: 391)
    private let fullMinSize = NSSize(width: 760, height: 480)
    private let miniMinSize = NSSize(width: 600, height: 420)
    private let miniDefaultSize = NSSize(width: 660, height: 520)
    private let fullDefaultSize = NSSize(width: 940, height: 620)

    private var window: NSWindow?
    /// 已经应用到窗口上的舞台；关窗后置空，下次重新创建 / 恢复窗口时重新套用。
    private var appliedStage: Stage?
    private var cancellables = Set<AnyCancellable>()

    private override init() {
        super.init()
        AppModel.shared.$archiveURL
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.contentDidChange() }
            }
            .store(in: &cancellables)
        ComposeArchiveState.shared.$isActive
            .dropFirst()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.contentDidChange() }
            }
            .store(in: &cancellables)
    }

    /// 是否给过用户界面（决定静默任务结束后要不要退出进程）。
    private(set) var hasShown = false

    /// 这个窗口是不是「启动流程顺手建出来的」。
    /// 只有这种窗口才允许被静默任务收回去；用户自己打开的窗口一律不动。
    private var autoShownAtLaunch = false

    var isVisible: Bool { window?.isVisible ?? false }

    /// 快捷键判定用：只有主窗口是 key window 时才响应空格 / 回车，
    /// 免得在系统弹窗、设置页里误触发。
    var shortcutWindow: NSWindow? { window }

    func show(auto: Bool = false, presentation: WindowPresentation? = nil) {
        let target: Stage
        if let presentation {
            target = presentation == .mini ? .mini : .full
            WindowPresentationStore.shared.mode = presentation
        } else if AppModel.shared.archiveURL == nil && !ComposeArchiveState.shared.isActive {
            target = .home
            WindowPresentationStore.shared.mode = .full
        } else if WindowPresentationStore.shared.mode == .mini && !ComposeArchiveState.shared.isActive {
            target = .mini
        } else {
            target = .full
        }

        if window == nil {
            window = makeWindow()
        }
        if appliedStage != target {
            applyStage(target, animated: false, saveCurrentFrame: appliedStage != nil && window?.isVisible == true)
        }

        appDbg("MainWindow.show auto=\(auto) stage=\(target) frame=\(window?.frame ?? .zero)")
        hasShown = true
        autoShownAtLaunch = auto
        if auto {
            // 启动后几秒内还没等到 URL 事件，就当作用户正常打开的窗口，不再回收。
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.autoShownAtLaunch = false
            }
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        appDbg("MainWindow.front frame=\(window?.frame ?? .zero)")
    }

    /// 在完整窗口与 Mini 窗口之间切换。窗口对象不变，只换布局、标题栏样式与尺寸位置记忆。
    func setPresentation(_ mode: WindowPresentation, animated: Bool = true) {
        let target: Stage = mode == .mini ? .mini : .full
        appDbg("setPresentation mode=\(mode.rawValue) applied=\(String(describing: appliedStage))")
        guard appliedStage != target else { return }
        applyStage(target, animated: animated, saveCurrentFrame: appliedStage != nil)
    }

    func togglePresentation() {
        let next: WindowPresentation = WindowPresentationStore.shared.mode == .mini ? .full : .mini
        setPresentation(next, animated: true)
    }

    func togglePinned() {
        WindowPresentationStore.shared.isPinned.toggle()
        window?.level = WindowPresentationStore.shared.isPinned ? .floating : .normal
    }

    /// 静默任务抢在窗口之前到达时，把启动流程顺手建出来的空窗口收回去。
    /// 用户自己打开过的窗口不动——他只是顺手在访达里右键一下，不该把窗口弄没。
    func retractIfEmpty() {
        guard autoShownAtLaunch, let window, window.isVisible else { return }
        guard AppModel.shared.archiveURL == nil, !AppModel.shared.isBusy else { return }
        autoShownAtLaunch = false
        window.orderOut(nil)
        // 这个窗口没真正给用户看过，撤回后仍按「纯静默启动」处理，任务跑完就退出。
        hasShown = false
    }

    /// 解压设置里勾了「关闭压缩包窗口」时用。
    func close() {
        window?.close()
    }

    /// 文件盒「放入工作区」打开创建页后，点窗口关闭按钮且还没保存时先弹确认框。
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let compose = ComposeArchiveState.shared
        guard compose.isActive, compose.fromFileBox, !compose.items.isEmpty else { return true }
        compose.requestClose(closeWindow: true)
        return false
    }

    /// 点红绿灯或 Mini 的关闭按钮：把当前归档 / 创建清单清掉。
    /// 窗口对象本身不释放（`isReleasedWhenClosed = false`），下次点 Dock 图标
    /// 复用同一个窗口，但内容已经是欢迎页，不会再莫名其妙回到上一次的压缩包。
    func windowWillClose(_ notification: Notification) {
        autoShownAtLaunch = false
        appliedStage = nil
        WindowPresentationStore.shared.isPinned = false
        WindowPresentationStore.shared.mode = .full
        window?.level = .normal
        AppModel.shared.returnToHome()
        AppDelegate.shared?.switchToAccessoryIfPossible()
    }

    // MARK: 舞台切换

    /// 内容在「欢迎页 / 归档浏览 / 创建清单」之间变化时，自动同步窗口大小和可缩放状态。
    private func contentDidChange() {
        guard let window, window.isVisible else { return }
        let hasArchive = AppModel.shared.archiveURL != nil
        let composing = ComposeArchiveState.shared.isActive
        appDbg("contentDidChange archive=\(hasArchive) composing=\(composing) applied=\(String(describing: appliedStage)) mode=\(WindowPresentationStore.shared.mode.rawValue)")

        if !hasArchive, !composing {
            if appliedStage != .home {
                applyStage(.home, animated: true, saveCurrentFrame: appliedStage != nil && appliedStage != .home)
            }
            return
        }

        if composing {
            if appliedStage != .full {
                applyStage(.full, animated: true, saveCurrentFrame: appliedStage != nil && appliedStage != .home)
            }
            return
        }

        // 归档已经加载。欢迎页打开归档 → 直接切到可缩放的完整浏览窗口。
        if appliedStage == .home {
            let target: Stage = (WindowPresentationStore.shared.mode == .mini) ? .mini : .full
            applyStage(target, animated: true, saveCurrentFrame: false)
        }
    }

    private func applyStage(_ target: Stage, animated: Bool, saveCurrentFrame: Bool) {
        appDbg("applyStage target=\(target) animated=\(animated) save=\(saveCurrentFrame)")
        WindowPresentationStore.shared.mode = target == .mini ? .mini : .full
        guard let window else { return }
        if saveCurrentFrame, let old = appliedStage, old != target, old != .home {
            window.saveFrame(usingName: frameName(for: old))
        }
        applyWindowStyle(target, to: window)

        let name = frameName(for: target)
        window.setFrameAutosaveName(name)
        let saved = savedFrame(named: name)
        let targetFrame: NSRect
        if target == .home {
            if let saved {
                targetFrame = homeFrame(origin: saved.origin)
            } else {
                targetFrame = defaultFrame(
                    for: .home,
                    relativeTo: window.isVisible ? window.frame : nil
                )
            }
        } else {
            targetFrame = saved ?? defaultFrame(
                for: target,
                relativeTo: window.isVisible ? window.frame : nil
            )
        }
        appliedStage = target

        if animated, window.isVisible {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                window.animator().setFrame(targetFrame, display: true)
            }
        } else {
            window.setFrame(targetFrame, display: true)
        }
        window.contentView?.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        appDbg("applyStage done stage=\(target) frame=\(window.frame)")
    }

    private func applyWindowStyle(_ stage: Stage, to window: NSWindow) {
        let huge = NSSize(width: 10_000, height: 10_000)
        switch stage {
        case .home:
            // 欢迎页：561×391 固定窗口，绿色缩放按钮禁用，标题栏融进欢迎页渐变。
            window.title = L("千梭")
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if window.styleMask.contains(.resizable) {
                window.styleMask.remove(.resizable)
            }
            window.isMovableByWindowBackground = true
            window.minSize = homeWindowSize
            window.maxSize = homeWindowSize
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.hasShadow = true
            window.level = .normal
            window.standardWindowButton(.closeButton)?.isHidden = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isEnabled = false
        case .full:
            if window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.remove(.fullSizeContentView)
            }
            if !window.styleMask.contains(.resizable) {
                window.styleMask.insert(.resizable)
            }
            window.titleVisibility = .visible
            window.titlebarAppearsTransparent = false
            window.isMovableByWindowBackground = false
            window.title = L("千梭")
            window.minSize = fullMinSize
            window.maxSize = huge
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
            window.level = WindowPresentationStore.shared.isPinned ? .floating : .normal
            window.standardWindowButton(.closeButton)?.isHidden = false
            window.standardWindowButton(.miniaturizeButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isHidden = false
            window.standardWindowButton(.zoomButton)?.isEnabled = true
        case .mini:
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if !window.styleMask.contains(.resizable) {
                window.styleMask.insert(.resizable)
            }
            window.isMovableByWindowBackground = true
            window.title = ""
            window.minSize = miniMinSize
            window.maxSize = huge
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = true
            window.level = WindowPresentationStore.shared.isPinned ? .floating : .normal
            window.standardWindowButton(.closeButton)?.isHidden = true
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
        }
    }

    private func makeWindow() -> NSWindow {
        appDbg("makeWindow begin")
        let hosting = NSHostingView(rootView: ContentView().environmentObject(AppModel.shared))
        appDbg("makeWindow hosting ready")
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: fullDefaultSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = L("千梭")
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }

    private func frameName(for stage: Stage) -> String {
        switch stage {
        case .home: return homeFrameName
        case .full: return fullFrameName
        case .mini: return miniFrameName
        }
    }

    private func savedFrame(named name: String) -> NSRect? {
        guard let raw = UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") else { return nil }
        let rect = NSRectFromString(raw)
        guard rect.width >= 200, rect.height >= 200 else { return nil }
        return rect
    }

    /// 欢迎页固定 561×391，只沿用保存的位置，不沿用尺寸。
    private func homeFrame(origin: NSPoint? = nil, relativeTo reference: NSRect? = nil) -> NSRect {
        let size = homeWindowSize
        var rect: NSRect
        if let origin {
            rect = NSRect(origin: origin, size: size)
        } else if let reference {
            rect = NSRect(
                x: reference.midX - size.width / 2,
                y: reference.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        } else {
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            rect = NSRect(
                x: screen.midX - size.width / 2,
                y: screen.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }
        if let screen = NSScreen.main?.visibleFrame {
            rect.origin.x = max(screen.minX, min(rect.origin.x, screen.maxX - rect.width))
            rect.origin.y = max(screen.minY, min(rect.origin.y, screen.maxY - rect.height))
        }
        return rect
    }

    private func defaultFrame(for stage: Stage, relativeTo reference: NSRect?) -> NSRect {
        if stage == .home {
            return homeFrame(relativeTo: reference)
        }
        let size = stage == .mini ? miniDefaultSize : fullDefaultSize
        if let reference {
            return NSRect(
                x: reference.midX - size.width / 2,
                y: reference.midY - size.height / 2,
                width: size.width,
                height: size.height
            )
        }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: screen.midX - size.width / 2,
            y: screen.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }
}

// MARK: - 菜单栏进度

/// 静默任务期间在菜单栏显示进度，随时可以取消。
/// 主窗口不出现时，这是用户唯一能看到「它在干活」的地方。
final class JobHUD: NSObject {
    static let shared = JobHUD()

    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    private var hideWork: DispatchWorkItem?
    private weak var model: AppModel?

    func show(for model: AppModel) {
        hideWork?.cancel()
        self.model = model

        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            button.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: L("千梭"))
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        }
        item.isVisible = true

        cancellables.removeAll()
        model.objectWillChange
            .sink { [weak self] _ in
                // objectWillChange 在改动之前发出，挪到下一拍再读，拿到的才是新值。
                DispatchQueue.main.async { self?.render() }
            }
            .store(in: &cancellables)

        render()
    }

    func hide(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            self?.statusItem?.isVisible = false
            self?.cancellables.removeAll()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func render() {
        guard let model, let item = statusItem else { return }

        item.button?.title = model.isBusy ? " \(model.progress)%" : " ✓"

        let status = NSMenuItem(title: model.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false

        let cancel = NSMenuItem(title: L("取消"), action: #selector(cancelJob), keyEquivalent: "")
        cancel.target = self
        cancel.isEnabled = model.isBusy

        // 任务真的卡住时（没有进程在跑、也没在等密码），给一个不用重启就能恢复的出口。
        let reset = NSMenuItem(title: L("复位卡住的任务"), action: #selector(resetStalled), keyEquivalent: "")
        reset.target = self
        reset.isEnabled = model.canResetStalledTask

        let menu = NSMenu()
        menu.addItem(status)
        menu.addItem(.separator())
        menu.addItem(cancel)
        menu.addItem(reset)
        item.menu = menu
    }

    @objc private func cancelJob() {
        model?.cancel()
    }

    @objc private func resetStalled() {
        model?.recoverIfStalled(force: true)
    }
}
