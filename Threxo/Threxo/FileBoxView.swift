import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

// MARK: - 数据

/// 文件盒里收集的一项。只记录原始位置，不拷贝、不移动用户的文件。
struct FileBoxItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let isDirectory: Bool
    var size: Int64?

    var name: String { url.lastPathComponent }
}

/// 文件盒的共享状态。菜单栏图标、弹出面板、创建页的未保存确认都读这一份。
final class FileBoxModel: ObservableObject {
    static let shared = FileBoxModel()

    @Published var items: [FileBoxItem] = []
    /// 中间「N 个文件」按钮切换：false 是堆叠预览，true 是网格汇总。
    @Published var isSummaryMode = false
    /// 图钉：置顶后点击面板外面不会自动收起，但仍可用关闭按钮关掉。
    @Published var isPinned = false
    @Published var isDropTargeted = false
    @Published var isCompressing = false
    @Published var isOrganizing = false
    /// 左下角闪电按钮的扇形快速操作是否展开。
    @Published var quickExpanded = false
    /// 文件盒内进入文件夹浏览的路径栈（空 = 文件盒根列表）。
    @Published var browseStack: [URL] = []
    /// 当前浏览文件夹里的条目。
    @Published var browseEntries: [FileBoxItem] = []
    @Published var isBrowseLoading = false

    private var collapseWork: DispatchWorkItem?
    private var lastSummaryToggle = Date.distantPast

    var isBrowsingFolder: Bool { !browseStack.isEmpty }
    var browsingFolder: URL? { browseStack.last }
    /// 汇总网格或文件夹浏览时卡片加高到 260×350，并显示滚动条。
    var isTallView: Bool { isSummaryMode || !browseStack.isEmpty }

    private init() {}

    // MARK: 收集

    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let fm = FileManager.default
        var added = false
        for url in urls {
            let std = url.standardizedFileURL
            let path = std.path
            guard !path.isEmpty, !items.contains(where: { $0.id == path }) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: path)
            let dir = isDir.boolValue
            items.append(FileBoxItem(
                id: path,
                url: std,
                isDirectory: dir,
                size: dir ? nil : (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            ))
            added = true
            if dir { computeDirectorySize(for: path) }
        }
        if added {
            if items.count == 1 { isSummaryMode = false }
            appDbg("filebox.add count=\(items.count)")
        }
    }

    /// 文件夹大小异步统计，先显示占位，算完回填。
    private func computeDirectorySize(for path: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var total: Int64 = 0
            if let enumerator = fm.enumerator(atPath: path) {
                for case let name as String in enumerator {
                    let full = (path as NSString).appendingPathComponent(name)
                    if let size = (try? fm.attributesOfItem(atPath: full))?[.size] as? NSNumber {
                        total += size.int64Value
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let index = self.items.firstIndex(where: { $0.id == path }) else { return }
                self.items[index].size = total
            }
        }
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        if items.isEmpty { isSummaryMode = false }
        appDbg("filebox.remove remain=\(items.count)")
    }

    /// 批量保留指定路径（整理到文件夹后，仅保留没能移动的条目）。
    func keepOnly(_ ids: Set<String>) {
        items.removeAll { !ids.contains($0.id) }
        if items.isEmpty {
            isSummaryMode = false
            resetBrowseState()
        }
        appDbg("filebox.keepOnly remain=\(items.count)")
    }

    func clear() {
        items = []
        isSummaryMode = false
        isDropTargeted = false
        resetBrowseState()
        collapseQuickActionsNow()
        appDbg("filebox.clear")
    }

    /// 快速压缩 / 整理到文件夹完成后，文件盒里只剩这个产物（压缩包或新建文件夹）。
    func replaceAll(with url: URL) {
        let std = url.standardizedFileURL
        let values = try? std.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        let isDir = values?.isDirectory ?? false
        items = [FileBoxItem(
            id: std.path,
            url: std,
            isDirectory: isDir,
            size: isDir ? nil : Int64(values?.fileSize ?? 0)
        )]
        isSummaryMode = false
        resetBrowseState()
    }

    func replace(_ old: FileBoxItem, with newURL: URL) {
        let std = newURL.standardizedFileURL
        guard let index = items.firstIndex(where: { $0.id == old.id }) else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: std.path)
        items[index] = FileBoxItem(
            id: std.path,
            url: std,
            isDirectory: old.isDirectory,
            size: old.isDirectory ? nil : (attrs?[.size] as? NSNumber)?.int64Value
        )
    }

    /// 堆叠预览 ↔ 文件汇总。加一点去抖，避免非激活面板里同一次点击
    /// 被重复派发成两次 toggle（表现就是按钮闪一下、视图没变）。
    func toggleSummaryMode() {
        let now = Date()
        guard now.timeIntervalSince(lastSummaryToggle) > 0.25 else { return }
        lastSummaryToggle = now
        collapseQuickActionsNow()
        // 不再套 withAnimation：NSButton 动作发生在 AppKit 事件循环里，
        // 动画事务偶尔会把 SwiftUI 的内容刷新推迟到下次重新打开面板。
        isSummaryMode.toggle()
    }

    // MARK: 文件盒内文件夹浏览

    /// 进入文件夹：把文件夹压入浏览栈并异步读取内容；支持层层进入子文件夹。
    func enterFolder(_ url: URL) {
        let std = url.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: std.path, isDirectory: &isDir),
              isDir.boolValue else { return }
        collapseQuickActionsNow()
        browseStack.append(std)
        loadBrowseEntries()
        appDbg("filebox.enterFolder \(std.lastPathComponent) depth=\(browseStack.count)")
    }

    /// 返回上一级；退到根时回到文件汇总网格。
    func goBackFolder() {
        guard !browseStack.isEmpty else { return }
        collapseQuickActionsNow()
        browseStack.removeLast()
        if browseStack.isEmpty {
            browseEntries = []
            isBrowseLoading = false
        } else {
            loadBrowseEntries()
        }
        appDbg("filebox.goBackFolder depth=\(browseStack.count)")
    }

    /// 点中间文件夹胶囊：直接退回文件汇总网格。
    func exitFolderBrowse() {
        guard !browseStack.isEmpty else { return }
        collapseQuickActionsNow()
        resetBrowseState()
        appDbg("filebox.exitFolderBrowse")
    }

    /// 面板收起时把文件夹浏览重置回根（保留汇总 / 堆叠模式选择）。
    func resetBrowsingOnHide() {
        guard !browseStack.isEmpty else { return }
        resetBrowseState()
    }

    private func resetBrowseState() {
        guard !browseStack.isEmpty || !browseEntries.isEmpty || isBrowseLoading else { return }
        browseStack = []
        browseEntries = []
        isBrowseLoading = false
    }

    private func loadBrowseEntries() {
        guard let folder = browseStack.last else { return }
        isBrowseLoading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            let urls = (try? fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: Array(keys),
                options: []
            )) ?? []
            let entries: [FileBoxItem] = urls.compactMap { url in
                let values = try? url.resourceValues(forKeys: keys)
                let isDir = values?.isDirectory ?? false
                return FileBoxItem(
                    id: url.path,
                    url: url,
                    isDirectory: isDir,
                    size: isDir ? nil : Int64(values?.fileSize ?? 0)
                )
            }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.browseStack.last == folder else { return }
                self.browseEntries = entries
                self.isBrowseLoading = false
            }
        }
    }

    // MARK: 快速操作展开 / 收起

    func expandQuickActions() {
        cancelQuickCollapse()
        guard !quickExpanded else { return }
        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
            quickExpanded = true
        }
    }

    func scheduleCollapseQuickActions() {
        cancelQuickCollapse()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                self.quickExpanded = false
            }
            self.collapseWork = nil
        }
        collapseWork = work
        // 鼠标离开闪电按钮 / 扇形图标后很快收起，不在界面上残留快捷操作。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func cancelQuickCollapse() {
        collapseWork?.cancel()
        collapseWork = nil
    }

    func collapseQuickActionsNow() {
        cancelQuickCollapse()
        guard quickExpanded else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            quickExpanded = false
        }
    }
}

// MARK: - 面板尺寸

/// 面板窗口尺寸与卡片位置。卡片窗口永远固定大小、固定位置；
/// 左下角扇形快速操作放在独立的小窗口里展开，避免卡片因为窗口缩放而跳动。
enum FileBoxMetrics {
    /// 卡片宽固定 260；堆叠预览高 260，汇总网格 / 文件夹浏览加高到 350 并带滚动条。
    static let cardWidth: CGFloat = 260
    static let compactCardHeight: CGFloat = 260
    static let tallCardHeight: CGFloat = 350
    static let topInset: CGFloat = 10
    static let bottomInset: CGFloat = 26
    static let sideInset: CGFloat = 20
    /// 扇形快速操作窗口：向左留出图标 + 悬停文字的空间，向下留出下半个扇形的空间。
    static let fanLeftExtension: CGFloat = 160
    static let fanRightExtension: CGFloat = 24
    static let fanBottomExtension: CGFloat = 44
    static let fanWindowWidth: CGFloat = fanLeftExtension + cardWidth + fanRightExtension
    static let windowWidth: CGFloat = sideInset * 2 + cardWidth
    static let cardX: CGFloat = sideInset
    /// 闪电按钮在卡片内的圆心（横向 12 内边距 + 18 半径）。
    static let lightningCardX: CGFloat = 12 + 18
    static let lightningCardY: CGFloat = 10 + 18

    static func cardHeight(tall: Bool) -> CGFloat {
        tall ? tallCardHeight : compactCardHeight
    }

    static func windowHeight(tall: Bool) -> CGFloat {
        topInset + cardHeight(tall: tall) + bottomInset
    }

    static func fanWindowHeight(tall: Bool) -> CGFloat {
        windowHeight(tall: tall) + fanBottomExtension
    }
}

// MARK: - 外观计算

/// 文件盒卡片、内容区、闪电按钮的主题色由设置里的「颜色 + 色彩浓度」实时算出。
/// 设置页的预览和菜单栏面板共用这一份公式，改设置立刻两边一致。
enum FileBoxAppearance {
    private static func clamp(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

    private static func mix(
        _ from: (Double, Double, Double),
        _ to: (Double, Double, Double),
        _ amount: Double
    ) -> Color {
        let t = clamp(amount)
        return Color(
            .sRGB,
            red: from.0 + (to.0 - from.0) * t,
            green: from.1 + (to.1 - from.1) * t,
            blue: from.2 + (to.2 - from.2) * t,
            opacity: 1
        )
    }

    static func cardColors(
        accent: SettingsStore.FileBoxAccent,
        intensity: Double,
        dark: Bool
    ) -> [Color] {
        let target = accent.rgb
        let i = clamp(intensity)
        if dark {
            return [
                mix((0.16, 0.16, 0.24), target, 0.62 * i),
                mix((0.11, 0.11, 0.17), target, 0.30 * i),
            ]
        }
        return [
            mix((0.92, 0.92, 0.96), target, 0.72 * i),
            mix((0.99, 0.99, 1.00), target, 0.38 * i),
        ]
    }

    static func bodyColors(
        accent: SettingsStore.FileBoxAccent,
        intensity: Double,
        dark: Bool
    ) -> [Color] {
        let target = accent.rgb
        let i = clamp(intensity)
        if dark {
            return [
                mix((0.13, 0.13, 0.18), target, 0.06 * i),
                mix((0.18, 0.18, 0.25), target, 0.20 * i),
            ]
        }
        return [
            mix((1.00, 1.00, 1.00), target, 0.04 * i),
            mix((0.975, 0.975, 0.995), target, 0.28 * i),
        ]
    }

    static func lightningColors(accent: SettingsStore.FileBoxAccent) -> [Color] {
        let target = accent.rgb
        return [
            mix(target, (1, 1, 1), 0.28),
            mix(target, (0, 0, 0), 0.12),
        ]
    }

    static func lightningShadow(accent: SettingsStore.FileBoxAccent) -> Color {
        let target = accent.rgb
        return Color(
            .sRGB,
            red: target.r,
            green: target.g,
            blue: target.b,
            opacity: 0.42
        )
    }
}

// MARK: - 视图

struct FileBoxView: View {
    @ObservedObject var model: FileBoxModel
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tall = model.isTallView
        card
            .frame(
                width: FileBoxMetrics.cardWidth,
                height: FileBoxMetrics.cardHeight(tall: tall)
            )
            .offset(x: FileBoxMetrics.cardX, y: FileBoxMetrics.topInset)
            .frame(
                width: FileBoxMetrics.windowWidth,
                height: FileBoxMetrics.windowHeight(tall: tall),
                alignment: .topLeading
            )
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                model.add(urls)
                return !urls.isEmpty
            } isTargeted: { targeted in
                model.isDropTargeted = targeted
            }
    }

    // MARK: 卡片

    private var card: some View {
        VStack(spacing: 0) {
            header
            bodyArea
            if !model.items.isEmpty {
                bottomBar
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.55), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.24), radius: 14, x: 0, y: 6)
    }

    private var cardBackground: some View {
        LinearGradient(
            colors: FileBoxAppearance.cardColors(
                accent: settings.fileBoxAccent,
                intensity: settings.fileBoxColorIntensity,
                dark: colorScheme == .dark
            ),
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var bodyGradient: LinearGradient {
        LinearGradient(
            colors: FileBoxAppearance.bodyColors(
                accent: settings.fileBoxAccent,
                intensity: settings.fileBoxColorIntensity,
                dark: colorScheme == .dark
            ),
            startPoint: .top,
            endPoint: .bottom
        )
    }

    // MARK: 顶部

    private var header: some View {
        HStack(spacing: 8) {
            Button {
                FileBoxController.shared.openMainWindow()
            } label: {
                HStack(spacing: 6) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("千梭"))
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(headerForeground)
                        Text(L("文件盒"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(headerForeground.opacity(0.82))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(Color.white.opacity(colorScheme == .dark ? 0.14 : 0.55))
                            )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("打开千梭主窗口"))

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                headerCircleButton(
                    symbol: model.isPinned ? "pin.fill" : "pin",
                    active: model.isPinned,
                    help: model.isPinned ? L("取消置顶") : L("置顶文件盒")
                ) {
                    model.isPinned.toggle()
                    appDbg("filebox.pin \(model.isPinned)")
                }
                headerCircleButton(
                    symbol: "xmark",
                    active: false,
                    help: L("关闭")
                ) {
                    FileBoxController.shared.hidePanel(resetPin: true)
                }
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.top, 9)
        .padding(.bottom, 7)
    }

    private var headerForeground: Color {
        colorScheme == .dark ? Color.white : Color(red: 0.14, green: 0.14, blue: 0.23)
    }

    private func headerCircleButton(
        symbol: String,
        active: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(
                        active
                            ? AnyShapeStyle(Color(red: 0.28, green: 0.52, blue: 0.98))
                            : AnyShapeStyle(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.72))
                    )
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(active ? Color.white : headerForeground)
            }
            .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: 中部内容区

    private var bodyArea: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(bodyGradient)
            if model.items.isEmpty {
                emptyBody
            } else if model.isBrowsingFolder {
                folderBrowseBody
            } else if model.isSummaryMode {
                summaryGrid
            } else {
                stackedBody
            }
            if model.isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .allowsHitTesting(false)
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(colorScheme == .dark ? 0.08 : 0.85),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyBody: some View {
        VStack(spacing: 7) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Color.primary.opacity(0.32))
            Text(L("把文件或文件夹拖到这里"))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 堆叠预览

    @ViewBuilder
    private var stackedBody: some View {
        if model.items.count == 1, let item = model.items.first {
            VStack(spacing: 8) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 92, height: 92)
                    .shadow(color: .black.opacity(0.16), radius: 6, y: 3)
                Text(item.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .truncationMode(.middle)
                    .padding(.horizontal, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contextMenu { FileBoxItemMenu(item: item, model: model) }
        } else {
            stackedCards
        }
    }

    private var stackedCards: some View {
        let recent = Array(model.items.suffix(3))
        return ZStack {
            ForEach(Array(recent.enumerated()), id: \.element.id) { index, item in
                let depth = recent.count - 1 - index
                FileBoxStackCard(item: item)
                    .rotationEffect(.degrees(depth == 0 ? 0 : (depth == 1 ? -7 : 5)))
                    .offset(
                        x: depth == 0 ? 0 : (depth == 1 ? -11 : 10),
                        y: depth == 0 ? 0 : (depth == 1 ? 5 : 9)
                    )
                    .scaleEffect(1 - CGFloat(depth) * 0.06)
                    .zIndex(Double(index))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 汇总网格

    private let gridColumns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    private var summaryGrid: some View {
        FileBoxScrollArea {
            LazyVGrid(columns: gridColumns, spacing: 6) {
                ForEach(model.items) { item in
                    FileBoxGridCell(
                        item: item,
                        showRemove: true,
                        onRemove: { model.remove(item.id) },
                        onOpen: { model.enterFolder(item.url) }
                    )
                    .contextMenu { FileBoxItemMenu(item: item, model: model) }
                }
            }
            .padding(8)
            .padding(.trailing, 4)
        }
    }

    // MARK: 文件夹内容浏览

    @ViewBuilder
    private var folderBrowseBody: some View {
        if model.isBrowseLoading {
            VStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(L("正在读取…"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.browseEntries.isEmpty {
            VStack(spacing: 7) {
                Image(systemName: "folder")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(Color.primary.opacity(0.30))
                Text(L("空文件夹"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            FileBoxScrollArea {
                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(model.browseEntries) { item in
                        FileBoxGridCell(
                            item: item,
                            showRemove: false,
                            onRemove: {},
                            onOpen: { model.enterFolder(item.url) }
                        )
                        .contextMenu { FileBoxBrowseItemMenu(item: item) }
                    }
                }
                .padding(8)
                .padding(.trailing, 4)
            }
        }
    }

    // MARK: 底部

    private var bottomBar: some View {
        HStack(spacing: 5) {
            lightningButton
            if model.isBrowsingFolder {
                backButton
            }
            Spacer(minLength: 2)
            if model.isBrowsingFolder {
                folderPill
            } else {
                summaryButton
            }
            Spacer(minLength: 2)
            trashButton
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var backButton: some View {
        Button {
            model.goBackFolder()
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.82))
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(headerForeground.opacity(0.86))
            }
            .frame(width: 32, height: 32)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.5), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(L("返回上一级"))
    }

    private var folderPill: some View {
        let name = model.browsingFolder?.lastPathComponent ?? L("文件夹")
        return Button {
            model.exitFolderBrowse()
        } label: {
            HStack(spacing: 4) {
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(
                        colorScheme == .dark ? Color.white : Color(red: 0.13, green: 0.13, blue: 0.20)
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 64)
                Image(systemName: "folder.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(red: 0.25, green: 0.62, blue: 0.98))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                Capsule().fill(colorScheme == .dark ? Color(white: 0.26) : Color.white)
            )
            .overlay(
                Capsule().strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.12 : 0.9), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.10), radius: 4, y: 1.5)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(name)
    }

    private var lightningButton: some View {
        Button {
            model.expandQuickActions()
        } label: {
            ZStack {
                Circle()
                    .fill(LinearGradient(
                        colors: FileBoxAppearance.lightningColors(accent: settings.fileBoxAccent),
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ))
                if model.isCompressing || model.isOrganizing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 36, height: 36)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
            .shadow(
                color: FileBoxAppearance.lightningShadow(accent: settings.fileBoxAccent),
                radius: 6,
                y: 2
            )
        }
        .buttonStyle(.plain)
        .disabled(model.isCompressing || model.isOrganizing)
        .help(L("快速操作"))
        .onHover { hovering in
            if hovering {
                model.expandQuickActions()
            } else {
                model.scheduleCollapseQuickActions()
            }
        }
    }

    private var summaryButton: some View {
        // 用 AppKit 的 NSButton 承载：菜单栏面板里 SwiftUI Button 的首击会被窗口
        // 激活流程吞掉，换成 NSButton 后点击一定触发切换。
        FileBoxSummaryPill(
            title: String(format: L("%d 个文件"), model.items.count),
            expanded: model.isSummaryMode
        ) {
            model.toggleSummaryMode()
        }
        .frame(width: 104, height: 32)
        .help(model.isSummaryMode ? L("切换为堆叠预览") : L("查看文件汇总"))
    }

    private var trashButton: some View {
        Button {
            model.collapseQuickActionsNow()
            model.clear()
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(colorScheme == .dark ? 0.16 : 0.78))
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(headerForeground.opacity(0.86))
            }
            .frame(width: 36, height: 36)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.5), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(L("清除文件盒"))
    }

}

// MARK: - 扇形快速操作（独立小窗口）

/// 闪电按钮的扇形菜单。放在卡片窗口左侧的独立透明窗口里，卡片本身不移动、不缩放，
/// 悬停 / 点击时位置完全稳定；每个按钮都是独立可点的 SwiftUI Button。
struct FileBoxQuickFanView: View {
    @ObservedObject var model: FileBoxModel
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.colorScheme) private var colorScheme

    /// 闪电按钮圆心在扇形窗口里的坐标（与卡片窗口同一屏幕基准换算而来）。
    private var lightningCenter: CGPoint {
        let cardHeight = FileBoxMetrics.cardHeight(tall: model.isTallView)
        return CGPoint(
            x: FileBoxMetrics.fanLeftExtension + FileBoxMetrics.lightningCardX,
            y: FileBoxMetrics.topInset + cardHeight - FileBoxMetrics.lightningCardY
        )
    }

    var body: some View {
        let center = lightningCenter
        // 按参考图红圈位置摆放：左上、左中、卡片左下角外侧。
        ZStack {
            FileBoxFanButton(
                title: L("放入工作区"),
                symbol: "macwindow.on.rectangle",
                center: CGPoint(x: center.x - 65, y: center.y - 24),
                model: model
            ) {
                FileBoxController.shared.putIntoWorkspace()
            }
            FileBoxFanButton(
                title: L("快速压缩"),
                symbol: "archivebox.fill",
                center: CGPoint(x: center.x - 50, y: center.y + 14),
                model: model
            ) {
                FileBoxController.shared.quickCompress()
            }
            FileBoxFanButton(
                title: L("放入文件夹"),
                symbol: "folder.badge.plus",
                // 往下挪，避免和卡片左下角边框重叠。
                center: CGPoint(x: center.x - 9, y: center.y + 56),
                model: model
            ) {
                FileBoxController.shared.organizeIntoDesktopFolder()
            }
        }
        .frame(
            width: FileBoxMetrics.fanWindowWidth,
            height: FileBoxMetrics.fanWindowHeight(tall: model.isTallView),
            alignment: .topLeading
        )
    }
}

/// 底栏「N 个文件」胶囊：用 NSButton 实现，避免 SwiftUI Button 在菜单栏面板里首击失效。
private struct FileBoxSummaryPill: NSViewRepresentable {
    let title: String
    let expanded: Bool
    let action: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeNSView(context: Context) -> FileBoxPillButtonView {
        let button = FileBoxPillButtonView(title: title, expanded: expanded)
        button.target = context.coordinator
        button.action = #selector(Coordinator.fire)
        return button
    }

    func updateNSView(_ nsView: FileBoxPillButtonView, context: Context) {
        context.coordinator.action = action
        nsView.update(title: title, expanded: expanded)
    }

    final class Coordinator: NSObject {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }

        @objc func fire() {
            action()
        }
    }
}

final class FileBoxPillButtonView: NSButton {
    private var titleText: String
    private var expanded: Bool

    init(title: String, expanded: Bool) {
        self.titleText = title
        self.expanded = expanded
        super.init(frame: NSRect(x: 0, y: 0, width: 104, height: 32))
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.masksToBounds = false
        focusRingType = .none
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 104, height: 32)
    }

    func update(title: String, expanded: Bool) {
        guard title != titleText || expanded != self.expanded else { return }
        titleText = title
        self.expanded = expanded
        updateAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let foreground = dark
            ? NSColor.white
            : NSColor(srgbRed: 0.13, green: 0.13, blue: 0.20, alpha: 1)
        attributedTitle = NSAttributedString(
            string: titleText,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: foreground,
            ]
        )
        image = NSImage(
            systemSymbolName: expanded ? "chevron.up" : "chevron.right",
            accessibilityDescription: nil
        )
        imagePosition = .imageTrailing
        imageHugsTitle = true
        contentTintColor = foreground.withAlphaComponent(0.6)
        setAccessibilityLabel(titleText)
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 0
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.10
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: 1.5)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(
            roundedRect: rect,
            xRadius: rect.height / 2,
            yRadius: rect.height / 2
        )
        if dark {
            NSColor(white: isHighlighted ? 0.34 : 0.26, alpha: 1).setFill()
        } else {
            NSColor.white.withAlphaComponent(isHighlighted ? 0.86 : 1).setFill()
        }
        path.fill()
        NSColor.white.withAlphaComponent(dark ? 0.12 : 0.9).setStroke()
        path.lineWidth = 1
        path.stroke()
        super.draw(dirtyRect)
    }
}

/// 单个扇形快速操作按钮：默认只显示小圆图标，鼠标悬停时才在左侧浮出文字。
private struct FileBoxFanButton: View {
    let title: String
    let symbol: String
    let center: CGPoint
    @ObservedObject var model: FileBoxModel
    let action: () -> Void

    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = FileBoxHoverState()

    var body: some View {
        let accent = settings.fileBoxAccent.rgb
        ZStack {
            if hover.isHovered {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.14, green: 0.14, blue: 0.23))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(width: 74)
                    .padding(.vertical, 5)
                    .background(
                        Capsule().fill(
                            colorScheme == .dark
                                ? Color.white.opacity(0.92)
                                : Color.white.opacity(0.97)
                        )
                    )
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 1.5)
                    .position(x: center.x - 58, y: center.y)
                    .transition(.opacity)
            }

            Button(action: action) {
                ZStack {
                    Circle().fill(
                        colorScheme == .dark
                            ? Color.white.opacity(0.92)
                            : Color.white.opacity(0.97)
                    )
                    Image(systemName: symbol)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(
                            Color(.sRGB, red: accent.r, green: accent.g, blue: accent.b, opacity: 1)
                        )
                }
                .frame(width: 32, height: 32)
                .contentShape(Circle())
                .shadow(color: .black.opacity(0.14), radius: 5, y: 1.5)
            }
            .buttonStyle(.plain)
            .frame(width: 32, height: 32)
            .position(x: center.x, y: center.y)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    hover.isHovered = hovering
                }
                if hovering {
                    model.cancelQuickCollapse()
                } else {
                    model.scheduleCollapseQuickActions()
                }
            }
            .help(title)
        }
    }
}

// MARK: - 文件盒滚动区（带常显滚动条）

private struct FileBoxScrollMetricsValue: Equatable {
    var contentHeight: CGFloat
    var viewportHeight: CGFloat
    var offsetY: CGFloat
}

private final class FileBoxScrollMetrics: ObservableObject {
    @Published var value = FileBoxScrollMetricsValue(contentHeight: 0, viewportHeight: 0, offsetY: 0)
}

/// 文件盒的网格 / 文件夹内容区：内容超出时始终显示右侧滚动条（细胶囊滑块），
/// 不依赖系统「滚动时显示滚动条」设置；滚轮 / 触控板滚动仍是原生 ScrollView 行为。
private struct FileBoxScrollArea<Content: View>: View {
    private let content: () -> Content

    init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    var body: some View {
        if #available(macOS 15.0, *) {
            FileBoxScrollArea15(content: content)
        } else {
            ScrollView { content() }
        }
    }
}

@available(macOS 15.0, *)
private struct FileBoxScrollArea15<Content: View>: View {
    let content: () -> Content
    @StateObject private var metrics = FileBoxScrollMetrics()

    var body: some View {
        ScrollView {
            content()
        }
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: FileBoxScrollMetricsValue.self) { geometry in
            FileBoxScrollMetricsValue(
                contentHeight: geometry.contentSize.height,
                viewportHeight: geometry.containerSize.height,
                offsetY: geometry.contentOffset.y - geometry.contentInsets.top
            )
        } action: { _, newValue in
            metrics.value = newValue
        }
        .overlay(alignment: .trailing) {
            if metrics.value.contentHeight > metrics.value.viewportHeight + 1 {
                FileBoxScrollbarIndicator(metrics: metrics)
            }
        }
    }
}

private struct FileBoxScrollbarIndicator: View {
    @ObservedObject var metrics: FileBoxScrollMetrics

    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = 5
            let trackHeight = max(0, geo.size.height - inset * 2)
            let contentHeight = max(metrics.value.contentHeight, 1)
            let viewportHeight = max(metrics.value.viewportHeight, 1)
            let ratio = min(1, viewportHeight / contentHeight)
            let thumbHeight = max(22, trackHeight * ratio)
            let maxOffset = max(1, contentHeight - viewportHeight)
            let progress = min(max(metrics.value.offsetY / maxOffset, 0), 1)
            let y = inset + progress * max(0, trackHeight - thumbHeight)

            Capsule()
                .fill(Color.primary.opacity(0.26))
                .frame(width: 6, height: thumbHeight)
                .offset(x: geo.size.width - 6 - 2, y: y)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 堆叠卡片 / 网格格子

private struct FileBoxStackCard: View {
    let item: FileBoxItem
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.22, green: 0.22, blue: 0.29) : Color.white)
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 74, height: 74)
        }
        .frame(width: 112, height: 126)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.black.opacity(colorScheme == .dark ? 0.25 : 0.07), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 8, y: 4)
    }
}

private struct FileBoxGridCell: View {
    let item: FileBoxItem
    var showRemove: Bool = true
    let onRemove: () -> Void
    let onOpen: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = FileBoxHoverState()

    var body: some View {
        VStack(spacing: 5) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 50, height: 50)
            Text(item.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 6)
        .padding(.top, 13)
        .padding(.bottom, 8)
        .frame(height: 110)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(
                    hover.isHovered
                        ? (colorScheme == .dark ? 0.16 : 0.09)
                        : (colorScheme == .dark ? 0.07 : 0.045)
                ))
        )
        .overlay(alignment: .topTrailing) {
            if showRemove {
                Button(action: onRemove) {
                    ZStack {
                        Circle()
                            .fill(colorScheme == .dark ? Color(white: 0.30) : Color.white)
                        Image(systemName: "minus")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.primary.opacity(0.8))
                    }
                    .frame(width: 20, height: 20)
                    .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
                }
                .buttonStyle(.plain)
                .padding(5)
                .help(L("从文件盒移除"))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            if item.isDirectory { onOpen() }
        }
        .onHover { hover.isHovered = $0 }
        .help(item.isDirectory ? String(format: L("打开文件夹：%@"), item.name) : item.name)
    }
}

/// 文件夹内容浏览里的条目右键菜单：只读操作，不影响文件盒收集清单。
private struct FileBoxBrowseItemMenu: View {
    let item: FileBoxItem

    var body: some View {
        Button(item.isDirectory ? L("打开文件夹") : L("打开")) {
            NSWorkspace.shared.open(item.url)
        }
        Button(L("在访达中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
        Button(L("拷贝路径")) {
            FileBoxActions.copyPath(item)
        }
    }
}

private final class FileBoxHoverState: ObservableObject {
    @Published var isHovered = false
}

// MARK: - 右键菜单

struct FileBoxItemMenu: View {
    let item: FileBoxItem
    @ObservedObject var model: FileBoxModel

    var body: some View {
        Button(item.isDirectory ? L("打开文件夹") : L("打开")) {
            NSWorkspace.shared.open(item.url)
        }
        Button(L("重命名")) {
            FileBoxActions.rename(item)
        }
        Divider()
        Button(L("拷贝")) {
            FileBoxActions.copy(item)
        }
        Button(L("在访达中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([item.url])
        }
        Button(L("分享")) {
            FileBoxController.shared.share(item.url)
        }
        Button(L("拷贝路径")) {
            FileBoxActions.copyPath(item)
        }
        Divider()
        Button(L("从文件盒移除"), role: .destructive) {
            model.remove(item.id)
        }
    }
}

enum FileBoxActions {
    static func copy(_ item: FileBoxItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([item.url as NSURL])
    }

    static func copyPath(_ item: FileBoxItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(item.url.path, forType: .string)
    }

    static func rename(_ item: FileBoxItem) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = L("重命名")
            alert.informativeText = L("输入新的名称")
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
            field.stringValue = item.url.lastPathComponent
            alert.accessoryView = field
            alert.addButton(withTitle: L("重命名"))
            alert.addButton(withTitle: L("取消"))
            alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            NSApp.activate(ignoringOtherApps: true)
            alert.window.makeKeyAndOrderFront(nil)
            field.selectText(nil)
            guard alert.runModal() == .alertFirstButtonReturn else { return }

            let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty,
                  newName != item.url.lastPathComponent,
                  !newName.contains("/"),
                  !newName.contains(":") else { return }
            let dest = item.url.deletingLastPathComponent().appendingPathComponent(newName)
            guard !FileManager.default.fileExists(atPath: dest.path) else {
                NSSound.beep()
                return
            }
            do {
                try FileManager.default.moveItem(at: item.url, to: dest)
                FileBoxModel.shared.replace(item, with: dest)
            } catch {
                NSSound.beep()
            }
        }
    }
}

// MARK: - 菜单栏控制器

/// 菜单栏图标 + 文件盒弹出面板。点击图标或把文件拖到图标 / 图标下方附近自动弹出。
final class FileBoxController: NSObject {
    static let shared = FileBoxController()

    private var statusItem: NSStatusItem?
    private var panel: FileBoxPanel?
    private var fanPanel: FileBoxPanel?
    private var hosting: NSHostingView<FileBoxView>?
    private var modelCancellables = Set<AnyCancellable>()

    private var outsideGlobalMonitor: Any?
    private var outsideLocalMonitor: Any?
    private var dragGlobalMonitor: Any?
    private var dragBaselineChangeCount = 0
    private var lastDragShow = Date.distantPast
    private var activityGlobalMonitor: Any?
    private var activityLocalMonitor: Any?
    private var idleTimer: Timer?
    private var lastIdleReset = Date.distantPast
    private var sharingPicker: NSSharingServicePicker?

    private override init() {
        super.init()
    }

    // MARK: 安装

    func install() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let image = NSImage(systemSymbolName: "shippingbox", accessibilityDescription: L("千梭文件盒"))
            image?.isTemplate = true
            button.image = image
            button.toolTip = L("千梭文件盒")
            let dropView = FileBoxStatusDropView(frame: button.bounds)
            dropView.autoresizingMask = [.width, .height]
            dropView.onToggle = { [weak self] in self?.togglePanel() }
            dropView.onDragEnter = { [weak self] in
                if self?.panel?.isVisible != true { self?.showPanel() }
            }
            dropView.onDrop = { [weak self] urls in
                self?.handleDrop(urls)
            }
            button.addSubview(dropView)
        }
        statusItem = item
        installDragMonitor()
        installActivityMonitor()

        FileBoxModel.shared.$quickExpanded
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] expanded in
                // 扇形菜单放在独立小窗口里展开 / 收起，卡片窗口本身不移动不缩放。
                self?.updateFanVisibility(expanded)
                self?.resetIdleTimer(force: true)
            }
            .store(in: &modelCancellables)

        // 设置页「启用千梭文件盒」：立即显示 / 隐藏菜单栏图标并收起面板。
        SettingsStore.shared.$fileBoxEnabled
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] enabled in
                self?.applyFileBoxEnabled(enabled)
            }
            .store(in: &modelCancellables)

        // 改动闲置时长后，当前已展开的面板按新时长重新计时。
        SettingsStore.shared.$fileBoxAutoCollapseDelay
            .dropFirst()
            .sink { [weak self] _ in
                self?.resetIdleTimer(force: true)
            }
            .store(in: &modelCancellables)

        // 收集 / 移除条目、切换汇总视图都算用户活动，重新计时。
        FileBoxModel.shared.$items
            .dropFirst()
            .sink { [weak self] _ in
                self?.resetIdleTimer(force: true)
            }
            .store(in: &modelCancellables)

        FileBoxModel.shared.$isSummaryMode
            .dropFirst()
            .sink { [weak self] summary in
                // @Published 在写入前广播：用回调里的新值算高度，别去读还没更新的模型属性。
                let tall = summary || !FileBoxModel.shared.browseStack.isEmpty
                self?.contentLayoutDidChange(tall: tall)
            }
            .store(in: &modelCancellables)

        // 进入 / 退出文件夹浏览：卡片高度在 260 与 350 之间切换。
        FileBoxModel.shared.$browseStack
            .dropFirst()
            .sink { [weak self] stack in
                let tall = FileBoxModel.shared.isSummaryMode || !stack.isEmpty
                self?.contentLayoutDidChange(tall: tall)
            }
            .store(in: &modelCancellables)

        FileBoxModel.shared.$browseEntries
            .dropFirst()
            .sink { [weak self] _ in
                self?.resetIdleTimer(force: true)
            }
            .store(in: &modelCancellables)

        FileBoxModel.shared.$isPinned
            .dropFirst()
            .sink { [weak self] pinned in
                if pinned {
                    self?.cancelIdleTimer()
                } else {
                    self?.resetIdleTimer(force: true)
                }
            }
            .store(in: &modelCancellables)

        applyFileBoxEnabled(SettingsStore.shared.fileBoxEnabled)
        appDbg("filebox.install enabled=\(SettingsStore.shared.fileBoxEnabled)")
    }

    private func applyFileBoxEnabled(_ enabled: Bool) {
        statusItem?.isVisible = enabled
        if !enabled {
            hidePanel(resetPin: true)
        }
        appDbg("filebox.enabled=\(enabled)")
    }

    // MARK: 面板

    private func makePanel() {
        let hosting = FileBoxHostingView(rootView: FileBoxView(model: FileBoxModel.shared))
        hosting.autoresizingMask = [.width, .height]
        let size = NSSize(
            width: FileBoxMetrics.windowWidth,
            height: FileBoxMetrics.windowHeight(tall: false)
        )
        let panel = FileBoxPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        // 不要开「背景拖动窗口」：那会让 SwiftUI 按钮的首击被窗口拖动吞掉，
        // 表现为按钮只闪一下、动作不触发。面板固定在菜单栏图标下方即可。
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.acceptsMouseMovedEvents = true
        panel.contentView = hosting
        panel.onCancel = { [weak self] in
            self?.hidePanel(resetPin: true)
        }
        self.panel = panel
        self.hosting = hosting
    }

    /// 扇形快速操作的独立透明窗口：只在展开时显示，收起即隐藏，不挡住后面的应用。
    private func makeFanPanel() {
        let hosting = FileBoxHostingView(rootView: FileBoxQuickFanView(model: FileBoxModel.shared))
        hosting.autoresizingMask = [.width, .height]
        let size = NSSize(
            width: FileBoxMetrics.fanWindowWidth,
            height: FileBoxMetrics.fanWindowHeight(tall: FileBoxModel.shared.isTallView)
        )
        let fan = FileBoxPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        fan.isOpaque = false
        fan.backgroundColor = .clear
        fan.hasShadow = false
        fan.level = .statusBar
        fan.hidesOnDeactivate = false
        fan.isReleasedWhenClosed = false
        fan.animationBehavior = .utilityWindow
        fan.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        fan.acceptsMouseMovedEvents = true
        fan.contentView = hosting
        fan.onCancel = { [weak self] in
            self?.hidePanel(resetPin: true)
        }
        fanPanel = fan
    }

    private func updateFanVisibility(_ expanded: Bool) {
        guard SettingsStore.shared.fileBoxEnabled else { return }
        guard let panel, panel.isVisible else { return }
        if expanded {
            if fanPanel == nil { makeFanPanel() }
            positionPanel()
            if let fan = fanPanel {
                fan.orderFrontRegardless()
                fan.makeKey()
                // 扇形窗口比卡片大；把卡片重新提到上层，透明区域就不会挡住卡片按钮。
                panel.orderFrontRegardless()
            }
            appDbg("filebox.fan show panel=\(panel.frame) fan=\(fanPanel?.frame ?? .zero)")
        } else if let fan = fanPanel, fan.isVisible {
            fan.orderOut(nil)
            if panel.isVisible { panel.makeKey() }
            appDbg("filebox.fan hide panel=\(panel.frame)")
        }
    }

    func togglePanel() {
        appDbg("filebox.toggle visible=\(panel?.isVisible ?? false)")
        if panel?.isVisible == true {
            hidePanel()
        } else {
            showPanel()
        }
    }

    func showPanel() {
        guard statusItem != nil, SettingsStore.shared.fileBoxEnabled else { return }
        if panel == nil { makePanel() }
        positionPanel()
        // 文件盒需要正常接收鼠标点击：显式激活应用，避免非激活窗口首击只闪不触发。
        NSApp.activate(ignoringOtherApps: true)
        if let panel {
            panel.orderFrontRegardless()
            panel.makeKey()
        }
        if FileBoxModel.shared.quickExpanded { updateFanVisibility(true) }
        installOutsideClickMonitor()
        resetIdleTimer(force: true)
        appDbg("filebox.show")
    }

    func hidePanel(resetPin: Bool = false) {
        if resetPin {
            FileBoxModel.shared.isPinned = false
        }
        FileBoxModel.shared.isDropTargeted = false
        FileBoxModel.shared.collapseQuickActionsNow()
        cancelIdleTimer()
        fanPanel?.orderOut(nil)
        panel?.orderOut(nil)
        removeOutsideClickMonitor()
        FileBoxModel.shared.resetBrowsingOnHide()
        appDbg("filebox.hide resetPin=\(resetPin)")
    }

    /// 汇总网格 / 文件夹浏览切换：保持卡片顶部不动，把窗口向下伸长或收短。
    private func contentLayoutDidChange(tall: Bool) {
        if let panel, panel.isVisible {
            positionPanel(tall: tall)
            appDbg("filebox.layout tall=\(tall) panel=\(panel.frame)")
        }
        resetIdleTimer(force: true)
        // AppKit 按钮动作里改的状态，SwiftUI 在原位宿主视图上有时不会立刻刷新可见窗口；
        // 直接把面板 contentView 换成一个全新的 NSHostingView，强制按最新状态重绘。
        DispatchQueue.main.async { [weak self] in
            self?.rebuildPanelContent()
        }
    }

    /// 用当前模型状态重建面板的 SwiftUI 宿主视图（内容切换、文件夹进出都走这里）。
    private func rebuildPanelContent() {
        guard let panel else { return }
        let size = NSSize(
            width: FileBoxMetrics.windowWidth,
            height: FileBoxMetrics.windowHeight(tall: FileBoxModel.shared.isTallView)
        )
        let fresh = FileBoxHostingView(rootView: FileBoxView(model: FileBoxModel.shared))
        fresh.frame = NSRect(origin: .zero, size: size)
        fresh.autoresizingMask = [.width, .height]
        panel.contentView = fresh
        hosting = fresh
        fresh.layoutSubtreeIfNeeded()
        fresh.needsDisplay = true
        fresh.displayIfNeeded()
        panel.display()
        panel.invalidateShadow()
        appDbg("filebox.rebuildContent tall=\(FileBoxModel.shared.isTallView)")
    }

    // MARK: 闲置后自动收起

    private func installActivityMonitor() {
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged]
        activityGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            guard let self, let panel = self.panel, panel.isVisible else { return }
            if self.boxContains(NSEvent.mouseLocation) {
                self.resetIdleTimer()
            }
        }
        activityLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if event.window === panel || event.window === self.fanPanel
                || self.boxContains(NSEvent.mouseLocation) {
                self.resetIdleTimer()
            }
            return event
        }
    }

    /// 鼠标是否落在卡片窗口或展开的扇形窗口内。
    private func boxContains(_ point: NSPoint) -> Bool {
        if let panel, panel.isVisible, panel.frame.contains(point) { return true }
        if let fan = fanPanel, fan.isVisible, fan.frame.contains(point) { return true }
        return false
    }

    /// 重新按「闲置后自动收起」开始计时；`force` 用于显示 / 添加文件等明确活动。
    private func resetIdleTimer(force: Bool = false) {
        guard let panel, panel.isVisible else { return }
        guard !FileBoxModel.shared.isPinned else { return }
        let now = Date()
        if !force, now.timeIntervalSince(lastIdleReset) < 0.25 { return }
        lastIdleReset = now
        cancelIdleTimer()
        let delay = max(1, min(6, SettingsStore.shared.fileBoxAutoCollapseDelay))
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.handleIdleTimeout()
        }
        RunLoop.main.add(timer, forMode: .common)
        idleTimer = timer
    }

    private func cancelIdleTimer() {
        idleTimer?.invalidate()
        idleTimer = nil
    }

    private func handleIdleTimeout() {
        idleTimer = nil
        guard let panel, panel.isVisible else { return }
        if FileBoxModel.shared.isPinned {
            return
        }
        appDbg("filebox.autoCollapse")
        hidePanel()
    }

    private func positionPanel(tall: Bool? = nil) {
        guard let panel else { return }
        let isTall = tall ?? FileBoxModel.shared.isTallView
        let height = FileBoxMetrics.windowHeight(tall: isTall)
        guard let iconFrame = statusButtonScreenFrame() else { return }

        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: iconFrame.midX, y: iconFrame.midY)) }
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        // 卡片左右居中在状态图标下方，再按屏幕钳制；窗口左上角按卡片位置反推。
        var cardScreenX = iconFrame.midX - FileBoxMetrics.cardWidth / 2
        cardScreenX = max(visible.minX + 8, min(cardScreenX, visible.maxX - FileBoxMetrics.cardWidth - 8))
        let windowTop = iconFrame.minY - 4
        let rect = NSRect(
            x: cardScreenX - FileBoxMetrics.cardX,
            y: windowTop - height,
            width: FileBoxMetrics.windowWidth,
            height: height
        )
        if panel.frame != rect {
            panel.setFrame(rect, display: true)
        }
        if let fan = fanPanel {
            // 扇形窗口与卡片窗口顶部对齐，向左 / 向下留出 270° 分布的按钮与文字。
            let fanHeight = FileBoxMetrics.fanWindowHeight(tall: isTall)
            let fanRect = NSRect(
                x: cardScreenX - FileBoxMetrics.fanLeftExtension,
                y: windowTop - fanHeight,
                width: FileBoxMetrics.fanWindowWidth,
                height: fanHeight
            )
            if fan.frame != fanRect {
                fan.setFrame(fanRect, display: true)
            }
        }
    }

    private func statusButtonScreenFrame() -> NSRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        let inWindow = button.convert(button.bounds, to: nil)
        return window.convertToScreen(inWindow)
    }

    // MARK: 面板外点击

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            self?.handleGlobalOutsideClick()
        }
        outsideLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleLocalClick(event)
            return event
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideGlobalMonitor {
            NSEvent.removeMonitor(monitor)
            outsideGlobalMonitor = nil
        }
        if let monitor = outsideLocalMonitor {
            NSEvent.removeMonitor(monitor)
            outsideLocalMonitor = nil
        }
    }

    private func handleGlobalOutsideClick() {
        guard let panel, panel.isVisible else { return }
        guard !FileBoxModel.shared.isPinned else { return }
        let mouse = NSEvent.mouseLocation
        if boxContains(mouse) { return }
        if let icon = statusButtonScreenFrame(),
           icon.insetBy(dx: -6, dy: -6).contains(mouse) { return }
        appDbg("filebox.outsideGlobal hide")
        hidePanel()
    }

    private func handleLocalClick(_ event: NSEvent) {
        guard let panel, panel.isVisible else { return }
        let window = event.window
        if window === panel || window === fanPanel {
            // 面板是 nonactivatingPanel：如果应用当前不在前台，第一次点击可能只闪一下
            // 而不触发 SwiftUI 按钮。事件派发前先激活应用并把该窗口设为 key。
            if !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
            }
            if let window, !window.isKeyWindow {
                window.makeKey()
            }
            resetIdleTimer()
            return
        }
        guard !FileBoxModel.shared.isPinned else { return }
        if let window, window !== panel {
            // 本应用弹窗、右键菜单等临时窗口都在面板之外，但不算「点了外面」。
            if window.level.rawValue >= NSWindow.Level.popUpMenu.rawValue { return }
            if window.frame.contains(NSEvent.mouseLocation) { return }
        }
        let mouse = NSEvent.mouseLocation
        if boxContains(mouse) { return }
        if let icon = statusButtonScreenFrame(),
           icon.insetBy(dx: -6, dy: -6).contains(mouse) { return }
        appDbg("filebox.outsideLocal hide window=\(window?.className ?? "nil")")
        hidePanel()
    }

    // MARK: 拖拽到图标 / 图标下方附近

    private func installDragMonitor() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged]
        dragGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleGlobalDrag(event)
        }
    }

    private func handleGlobalDrag(_ event: NSEvent) {
        // 记录按下瞬间拖拽剪贴板的 changeCount：只有本次按下真的启动了文件拖拽，
        // changeCount 才会变化。否则上一次拖拽残留的 fileURL 会让普通点击菜单栏也误弹文件盒。
        if event.type == .leftMouseDown {
            dragBaselineChangeCount = NSPasteboard(name: .drag).changeCount
            return
        }
        guard event.type == .leftMouseDragged else { return }
        guard SettingsStore.shared.fileBoxEnabled else { return }
        guard panel?.isVisible != true else { return }
        guard hotspotContains(NSEvent.mouseLocation) else { return }
        guard Date().timeIntervalSince(lastDragShow) > 0.5 else { return }
        let pb = NSPasteboard(name: .drag)
        guard pb.changeCount != dragBaselineChangeCount else { return }
        guard pb.availableType(from: [.fileURL]) != nil else { return }
        lastDragShow = Date()
        DispatchQueue.main.async { [weak self] in
            guard self?.panel?.isVisible != true else { return }
            self?.showPanel()
        }
        appDbg("filebox.autoShowForDrag")
    }

    private func hotspotContains(_ point: NSPoint) -> Bool {
        guard let icon = statusButtonScreenFrame() else { return false }
        let sensitivity = min(max(SettingsStore.shared.fileBoxDropSensitivity, 0), 1)
        // 0 档 = 仅拖到图标本身；档位越高，图标下方可触发自动弹出的范围越大。
        if sensitivity <= 0.01 {
            return icon.insetBy(dx: -2, dy: -2).contains(point)
        }
        let padX = 20 + 140 * sensitivity
        let padBelow = 40 + 280 * sensitivity
        let hotspot = NSRect(
            x: icon.minX - padX,
            y: icon.minY - padBelow,
            width: icon.width + padX * 2,
            height: icon.height + padBelow + 6
        )
        return hotspot.contains(point)
    }

    private func handleDrop(_ urls: [URL]) {
        guard SettingsStore.shared.fileBoxEnabled else { return }
        guard !urls.isEmpty else { return }
        FileBoxModel.shared.add(urls)
        if panel?.isVisible != true { showPanel() }
        resetIdleTimer(force: true)
    }

    // MARK: 操作

    /// 点击左上角 logo：收起文件盒并打开千梭主窗口。
    func openMainWindow() {
        hidePanel(resetPin: true)
        MainWindowController.shared.show()
    }

    /// 5.2 快速压缩：直接压到桌面，完成后文件盒只剩这个压缩文件。
    func quickCompress() {
        let box = FileBoxModel.shared
        let urls = box.items.map(\.url)
        guard !urls.isEmpty, !box.isCompressing, !box.isOrganizing else { return }
        guard AppModel.shared.canStartTask() else {
            NSSound.beep()
            return
        }
        box.collapseQuickActionsNow()
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
        box.isCompressing = true
        appDbg("filebox.quickCompress count=\(urls.count)")
        AppModel.shared.quickCompress(sources: urls, to: desktop) { produced in
            box.isCompressing = false
            if let produced {
                box.replaceAll(with: produced)
                appDbg("filebox.quickCompress done dest=\(produced.path)")
                CompletionToast.shared.show(
                    title: L("快速压缩完成"),
                    message: String(format: L("已保存到桌面：%@"), produced.lastPathComponent)
                )
            } else {
                appDbg("filebox.quickCompress failed")
                CompletionToast.shared.show(
                    title: L("压缩失败"),
                    message: L("文件盒里的文件已保留，可以再试一次。"),
                    symbol: "exclamationmark.triangle.fill"
                )
            }
        }
    }

    /// 把文件盒内容整理进桌面新建的文件夹：逐个移动到「千梭整理」文件夹里。
    /// 全部成功时文件盒只剩这个新文件夹；部分失败时失败项留在文件盒里。
    func organizeIntoDesktopFolder() {
        let box = FileBoxModel.shared
        let urls = box.items.map(\.url)
        guard !urls.isEmpty, !box.isOrganizing, !box.isCompressing else { return }
        box.collapseQuickActionsNow()
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Desktop")
        let baseName = L("千梭整理")
        let sourceIDs = Set(urls.map { $0.standardizedFileURL.path })
        box.isOrganizing = true
        appDbg("filebox.organize count=\(urls.count)")

        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default
            var folder = desktop.appendingPathComponent(baseName, isDirectory: true)
            var counter = 2
            while fm.fileExists(atPath: folder.path) {
                folder = desktop.appendingPathComponent("\(baseName) \(counter)", isDirectory: true)
                counter += 1
            }
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                let detail = error.localizedDescription
                DispatchQueue.main.async {
                    box.isOrganizing = false
                    CompletionToast.shared.show(
                        title: L("整理失败"),
                        message: String(format: L("无法在桌面创建文件夹：%@"), detail),
                        symbol: "exclamationmark.triangle.fill"
                    )
                }
                return
            }

            var movedIDs: Set<String> = []
            var failedCount = 0
            for url in urls {
                let destination = Self.uniqueDestination(for: url, in: folder)
                do {
                    try fm.moveItem(at: url, to: destination)
                    movedIDs.insert(url.standardizedFileURL.path)
                } catch {
                    failedCount += 1
                }
            }

            DispatchQueue.main.async {
                box.isOrganizing = false
                if movedIDs.isEmpty {
                    try? fm.removeItem(at: folder)
                    appDbg("filebox.organize failed all")
                    CompletionToast.shared.show(
                        title: L("整理失败"),
                        message: L("没能把文件移动到桌面文件夹，文件盒内容已保留。"),
                        symbol: "exclamationmark.triangle.fill"
                    )
                    return
                }
                if failedCount == 0 {
                    box.replaceAll(with: folder)
                    appDbg("filebox.organize done folder=\(folder.path)")
                    CompletionToast.shared.show(
                        title: L("已整理到文件夹"),
                        message: String(
                            format: L("已将 %d 项移动到桌面「%@」"),
                            movedIDs.count,
                            folder.lastPathComponent
                        )
                    )
                } else {
                    let remaining = sourceIDs.subtracting(movedIDs)
                    box.keepOnly(remaining)
                    appDbg("filebox.organize partial moved=\(movedIDs.count) failed=\(failedCount)")
                    CompletionToast.shared.show(
                        title: L("部分文件未能移动"),
                        message: String(
                            format: L("已整理 %d 项，%d 项留在文件盒里。"),
                            movedIDs.count,
                            failedCount
                        ),
                        symbol: "exclamationmark.triangle.fill"
                    )
                }
                self.resetIdleTimer(force: true)
            }
        }
    }

    /// 目标文件夹里已有同名条目时，追加「 2」「 3」…，绝不覆盖。
    private static func uniqueDestination(for url: URL, in folder: URL) -> URL {
        let fm = FileManager.default
        let name = url.lastPathComponent
        var candidate = folder.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) else { return candidate }
        let ext = url.pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            candidate = folder.appendingPathComponent(next)
            counter += 1
        }
        return candidate
    }

    /// 5.1 放入工作区：把文件盒内容装进创建压缩包窗口；关闭且不保存时走未保存确认。
    func putIntoWorkspace() {
        let box = FileBoxModel.shared
        let urls = box.items.map(\.url)
        guard !urls.isEmpty, !box.isOrganizing, !box.isCompressing else { return }
        collapseAndHideForWorkspace()
        appDbg("filebox.putIntoWorkspace count=\(urls.count)")
        MainWindowController.shared.show(presentation: .full)
        ComposeArchiveState.shared.activate(sources: urls, fromFileBox: true)
    }

    private func collapseAndHideForWorkspace() {
        hidePanel(resetPin: true)
    }

    func share(_ url: URL) {
        guard let view = panel?.contentView else { return }
        let picker = NSSharingServicePicker(items: [url])
        sharingPicker = picker
        let rect = NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        picker.show(relativeTo: rect, of: view, preferredEdge: .minY)
    }

    #if DEBUG
    var debugPanelFrame: NSRect { panel?.frame ?? .zero }

    /// 在窗口层级里找到底栏「N 个文件」的 NSButton 并触发点击，复现真实鼠标路径。
    @discardableResult
    func debugClickSummaryButton() -> Bool {
        guard let content = panel?.contentView,
              let button = Self.findPillButton(in: content) else { return false }
        button.performClick(nil)
        return true
    }

    private static func findPillButton(in view: NSView) -> FileBoxPillButtonView? {
        if let button = view as? FileBoxPillButtonView { return button }
        for sub in view.subviews {
            if let found = findPillButton(in: sub) { return found }
        }
        return nil
    }

    func debugSnapshotPanel(to path: String) {
        guard let content = panel?.contentView else { return }
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return }
        content.cacheDisplay(in: content.bounds, to: rep)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
    #endif
}

// MARK: - 面板窗口 / 状态栏拖拽视图

final class FileBoxPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// 非激活面板：第一次点击按钮也直接生效，不需要先点一下把面板激活。
final class FileBoxHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// 铺在状态栏按钮上的透明接收层：左键切换面板，拖入文件直接收进文件盒。
final class FileBoxStatusDropView: NSView {
    var onToggle: (() -> Void)?
    var onDragEnter: (() -> Void)?
    var onDrop: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        (superview as? NSStatusBarButton)?.highlight(true)
        onToggle?()
    }

    override func mouseUp(with event: NSEvent) {
        (superview as? NSStatusBarButton)?.highlight(false)
    }

    override func rightMouseDown(with event: NSEvent) {
        (superview as? NSStatusBarButton)?.highlight(true)
        defer { (superview as? NSStatusBarButton)?.highlight(false) }
        let menu = NSMenu()
        menu.autoenablesItems = false

        let openItem = NSMenuItem(title: L("打开千梭"), action: #selector(openMainFromMenu), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let settingsItem = NSMenuItem(title: L("设置"), action: #selector(openSettingsFromMenu), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("退出"), action: #selector(quitFromMenu), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func openMainFromMenu() {
        FileBoxController.shared.openMainWindow()
    }

    @objc private func openSettingsFromMenu() {
        FileBoxController.shared.hidePanel(resetPin: true)
        SettingsWindowController.shared.show()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else { return [] }
        onDragEnter?()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        fileURLs(from: sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = fileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    private func fileURLs(from sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
    }
}
