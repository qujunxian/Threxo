import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers

// MARK: - 窗口形态

/// 主窗口的两种形态：完整窗口与 Mini 窗口。同一窗口切换，不另开窗。
enum WindowPresentation: String {
    case full
    case mini
}

/// 供 SwiftUI 与 `MainWindowController` 共享的窗口形态状态。
final class WindowPresentationStore: ObservableObject {
    static let shared = WindowPresentationStore()

    @Published var mode: WindowPresentation = .full
    @Published var isPinned = false
}

/// 单行 / 单元格的悬浮状态。
final class MiniHoverState: ObservableObject {
    @Published var isHovered = false
}

/// Mini 窗口里的临时交互状态（快速操作菜单是否展开，以及离开后的延迟折叠）。
final class MiniWindowState: ObservableObject {
    @Published var quickExpanded = false
    private var collapseWork: DispatchWorkItem?

    /// 鼠标进入快速解压按钮区域：立即展开另外两个操作。
    func expandQuickActions() {
        cancelCollapse()
        guard !quickExpanded else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            quickExpanded = true
        }
    }

    /// 鼠标离开按钮区域：约 1.5 秒后自动折叠；期间重新进入会取消。
    func scheduleCollapse() {
        cancelCollapse()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                self.quickExpanded = false
            }
            self.collapseWork = nil
        }
        collapseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    func cancelCollapse() {
        collapseWork?.cancel()
        collapseWork = nil
    }

    func collapseNow() {
        cancelCollapse()
        guard quickExpanded else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            quickExpanded = false
        }
    }
}

// MARK: - Mini 窗口视图

/// Mini 形态：无标题栏的轻量窗口，自绘顶部、面包屑、简洁列表 / 图标视图与底部操作条。
/// 与完整形态共用 `AppModel` 与 `BrowserState`，切换形态时选中状态与当前层级不丢。
struct MiniArchiveView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var browser: BrowserState
    let drop: DropState

    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var presentation = WindowPresentationStore.shared
    @ObservedObject private var themeStore = ThemeStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var state = MiniWindowState()

    private var archiveName: String {
        model.archiveURL?.lastPathComponent ?? L("千梭")
    }

    private var currentPath: String { browser.iconPath.last ?? "" }

    private var nodes: [ArchiveNode] {
        if model.treeNodes.isEmpty {
            // 超大归档不建树：与完整形态的图标视图一致，退回扁平条目。
            return model.entries.map { entry in
                ArchiveNode(
                    path: entry.path,
                    name: (entry.path as NSString).lastPathComponent,
                    size: entry.size,
                    packedSize: entry.packedSize,
                    modified: entry.modified,
                    isDirectory: entry.isDirectory
                )
            }
        }
        return model.childrenIndex[currentPath] ?? []
    }

    private var canOpenSelectedFile: Bool {
        guard model.selection.count == 1, let path = model.selection.first,
              let entry = model.entries.first(where: { $0.path == path }) else { return false }
        return !entry.isDirectory
    }

    var body: some View {
        ZStack {
            miniBackground

            VStack(spacing: 0) {
                header
                breadcrumbBar
                contentArea
                Spacer(minLength: 0)
                bottomBar
            }
        }
        .frame(minWidth: 600, minHeight: 420)
        .appTheme(themeStore.theme)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.10), lineWidth: 0.5)
        )
        .overlay(alignment: .bottom) { quickActionOverlay }
        .onAppear { normalizePathIfNeeded() }
        .onChange(of: model.archiveURL) { _, _ in
            browser.iconPath = []
            state.collapseNow()
        }
        .onChange(of: model.selection) { _, _ in
            state.collapseNow()
        }
        .onDisappear {
            state.cancelCollapse()
        }
    }

    // MARK: 背景

    @ViewBuilder
    private var miniBackground: some View {
        if settings.miniGlassMaterial {
            ZStack {
                MiniGlassBackground(material: .underWindowBackground, blending: .behindWindow)
                if colorScheme == .dark {
                    Color(red: 0.12, green: 0.12, blue: 0.14)
                        .opacity(0.78)
                } else {
                    Color.white
                        .opacity(0.62)
                }
            }
        } else {
            Color(nsColor: .windowBackgroundColor)
        }
    }

    // MARK: 顶部

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            archiveIcon
                .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(archiveName)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if model.isArchiveEncrypted {
                        ZStack {
                            Circle()
                                .fill(Color.orange.opacity(0.9))
                                .frame(width: 20, height: 20)
                            Image(systemName: "lock.fill")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .help(L("含加密条目"))
                    }
                }
                Text(String(format: L("%@ · %d 个项目"), model.archiveTypeName, model.entryCount))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 26, height: 26)
                Text("Mini")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(Color.primary.opacity(0.07))
                    )
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .overlay(WindowDragHandle { model.selection = [] })
    }

    @ViewBuilder
    private var archiveIcon: some View {
        if let url = model.archiveURL {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "doc.zipper")
                .font(.system(size: 26))
                .foregroundStyle(.orange)
        }
    }

    // MARK: 面包屑

    private var breadcrumbBar: some View {
        HStack(spacing: 8) {
            breadcrumbButton(symbol: "chevron.left", enabled: !browser.iconPath.isEmpty, help: L("返回上一级")) {
                if !browser.iconPath.isEmpty { browser.iconPath.removeLast() }
            }
            breadcrumbButton(symbol: "chevron.up", enabled: !browser.iconPath.isEmpty, help: L("回到归档根目录")) {
                browser.iconPath = []
            }

            HStack(spacing: 5) {
                archiveIcon
                    .frame(width: 15, height: 15)
                Button {
                    browser.iconPath = []
                } label: {
                    Text(archiveName)
                        .font(.system(size: 11.5, weight: browser.iconPath.isEmpty ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .layoutPriority(-1)

                ForEach(Array(browser.iconPath.enumerated()), id: \.offset) { index, path in
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Button {
                        browser.iconPath = Array(browser.iconPath.prefix(index + 1))
                    } label: {
                        Text((path as NSString).lastPathComponent)
                            .font(.system(size: 11.5, weight: index == browser.iconPath.count - 1 ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(-1)
                }

                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()

            miniViewToggle
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04), lineWidth: 0.5)
        )
        .padding(.horizontal, 18)
    }

    private func breadcrumbButton(
        symbol: String,
        enabled: Bool,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(enabled ? Color.secondary : Color.secondary.opacity(0.35))
                .frame(width: 20, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(help)
    }

    private var miniViewToggle: some View {
        HStack(spacing: 2) {
            ForEach(SettingsStore.miniBrowseModes) { mode in
                Button {
                    settings.miniBrowseMode = mode
                } label: {
                    Image(systemName: mode.symbolName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(settings.miniBrowseMode == mode ? Color.white : Color.secondary)
                        .frame(width: 26, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(settings.miniBrowseMode == mode ? Color.accentColor : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help(mode.title)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06))
        )
    }

    // MARK: 内容

    @ViewBuilder
    private var contentArea: some View {
        if model.isBusy && model.entries.isEmpty {
            VStack(spacing: 8) {
                ProgressView()
                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if nodes.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: model.searchText.isEmpty ? "doc.zipper" : "magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text(model.searchText.isEmpty ? L("这个归档是空的") : L("没有匹配的条目"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            switch settings.miniBrowseMode {
            case .icon:
                MiniEntryGridView(
                    model: model,
                    nodes: nodes,
                    onSelect: { model.selection = [$0.path] },
                    onOpen: openEntry
                )
            default:
                MiniEntryListView(
                    model: model,
                    nodes: nodes,
                    onSelect: { model.selection = [$0.path] },
                    onOpen: openEntry
                )
            }
        }
    }

    private func openEntry(_ node: ArchiveNode) {
        model.selection = [node.path]
        if node.isDirectory {
            browser.iconPath.append(node.path)
            model.selection = []
        } else if model.canOpenNested(path: node.path, isDirectory: node.isDirectory) {
            model.openNestedArchive(path: node.path)
        } else {
            model.openSelectedFileWithDefaultApp()
        }
    }

    private func normalizePathIfNeeded() {
        guard !browser.iconPath.isEmpty, !model.treeNodes.isEmpty else { return }
        let last = browser.iconPath.last ?? ""
        if model.childrenIndex[last] == nil {
            browser.iconPath = []
        }
    }

    // MARK: 底部操作条

    private var bottomBar: some View {
        HStack(spacing: 8) {
            MiniCircleButton(
                symbol: "xmark",
                help: L("关闭窗口"),
                tint: settings.miniColoredControls ? Color.red : nil,
                isActive: false
            ) {
                MainWindowController.shared.close()
            }
            MiniCircleButton(
                symbol: presentation.isPinned ? "pin.fill" : "pin",
                help: presentation.isPinned ? L("取消窗口置顶") : L("窗口置顶"),
                tint: settings.miniColoredControls ? Color.blue : nil,
                isActive: presentation.isPinned
            ) {
                MainWindowController.shared.togglePinned()
            }
            MiniCircleButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                help: L("切换到完整窗口（⌘⇧M）"),
                tint: settings.miniColoredControls ? Color.accentColor : nil,
                isActive: false
            ) {
                MainWindowController.shared.setPresentation(.full, animated: true)
            }

            Spacer(minLength: 0)

            ActionPill {
                ActionButton(
                    title: L("预览"),
                    symbol: "eye",
                    shortcut: L("空格"),
                    isEnabled: model.canPreviewSelection,
                    help: model.canPreviewSelection
                        ? L("用系统 QuickLook 预览选中项（空格）")
                        : L("选中一个文件后就能预览")
                ) { model.previewCurrent() }
                ActionButton(
                    title: L("全部解压"),
                    symbol: "arrow.down.to.line",
                    shortcut: "⏎",
                    isEnabled: !model.entries.isEmpty && !model.isBusy,
                    help: L("把整个压缩包解到新文件夹（回车）")
                ) { model.extractAll() }
            }
            .disabled(model.isBusy)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: 选中后的快速操作

    @ViewBuilder
    private var quickActionOverlay: some View {
        if !model.selection.isEmpty, model.archiveURL != nil {
            VStack(spacing: 8) {
                if state.quickExpanded {
                    QuickPillButton(title: L("解压到…"), symbol: "folder", isEnabled: !model.isBusy) {
                        state.collapseNow()
                        model.extractPaths(Array(model.selection), choosingDestination: true)
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                    QuickPillButton(
                        title: L("打开文件"),
                        symbol: "arrow.up.forward.app",
                        isEnabled: canOpenSelectedFile && !model.isBusy
                    ) {
                        state.collapseNow()
                        model.openSelectedFileWithDefaultApp()
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
                QuickPillButton(
                    title: L("快速解压"),
                    symbol: "bolt.fill",
                    isEnabled: !model.isBusy
                ) {
                    state.collapseNow()
                    model.extractPaths(Array(model.selection), choosingDestination: false)
                }
            }
            .padding(.bottom, 12)
            .onHover { inside in
                if inside {
                    state.expandQuickActions()
                } else {
                    state.scheduleCollapse()
                }
            }
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

// MARK: - 列表

private struct MiniEntryListView: View {
    @ObservedObject var model: AppModel
    let nodes: [ArchiveNode]
    let onSelect: (ArchiveNode) -> Void
    let onOpen: (ArchiveNode) -> Void

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(nodes) { node in
                        MiniListRow(node: node, selected: model.selection.contains(node.path))
                            .onTapGesture(count: 2) { onOpen(node) }
                            .onTapGesture { onSelect(node) }
                            .contextMenu {
                                if model.canOpenNested(path: node.path, isDirectory: node.isDirectory) {
                                    Button(L("打开内嵌压缩包")) { model.openNestedArchive(path: node.path) }
                                    Divider()
                                }
                                Button(L("快速解压")) {
                                    model.selection = [node.path]
                                    model.extractPaths(model.targets(for: node.path), choosingDestination: false)
                                }
                                Button(L("解压到…")) {
                                    model.selection = [node.path]
                                    model.extractPaths(model.targets(for: node.path), choosingDestination: true)
                                }
                                if !node.isDirectory {
                                    Button(L("打开文件")) {
                                        model.selection = [node.path]
                                        model.openSelectedFileWithDefaultApp()
                                    }
                                }
                            }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                .background(
                    BlankAreaClickCatcher { model.selection = [] }
                )
            }
        }
    }
}

private struct MiniListRow: View {
    let node: ArchiveNode
    let selected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = MiniHoverState()

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: MiniFileIcon.image(for: node.name, isDirectory: node.isDirectory))
                .resizable()
                .interpolation(.high)
                .frame(width: 20, height: 20)
            Text(node.name)
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(node.isDirectory ? "—" : ByteFormatter.string(node.size))
                .font(.system(size: 11.5))
                .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(background)
        )
        .contentShape(Rectangle())
        .onHover { hover.isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.isHovered)
        .animation(.easeOut(duration: 0.12), value: selected)
    }

    private var background: Color {
        if selected { return Color.accentColor }
        guard hover.isHovered else { return Color.clear }
        return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.055)
    }
}

// MARK: - 图标

private struct MiniEntryGridView: View {
    @ObservedObject var model: AppModel
    let nodes: [ArchiveNode]
    let onSelect: (ArchiveNode) -> Void
    let onOpen: (ArchiveNode) -> Void

    private let columns = [GridItem(.adaptive(minimum: 104, maximum: 122), spacing: 12)]

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(nodes) { node in
                        MiniGridCell(node: node, selected: model.selection.contains(node.path))
                            .onTapGesture(count: 2) { onOpen(node) }
                            .onTapGesture { onSelect(node) }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, minHeight: geo.size.height, alignment: .top)
                .background(
                    BlankAreaClickCatcher { model.selection = [] }
                )
            }
        }
    }
}

private struct MiniGridCell: View {
    let node: ArchiveNode
    let selected: Bool

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = MiniHoverState()

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(tileBackground)
                Image(nsImage: MiniFileIcon.image(for: node.name, isDirectory: node.isDirectory))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 54, height: 54)
            }
            .frame(height: 78)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(tileBorder, lineWidth: 1)
            )
            Text(node.name)
                .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .truncationMode(.middle)
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
            Text(node.isDirectory ? L("文件夹") : ByteFormatter.string(node.size))
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(height: 142)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color.accentColor.opacity(0.10)
                    : (hover.isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.035) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(cellBorder, lineWidth: selected ? 1.5 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hover.isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hover.isHovered)
        .animation(.easeOut(duration: 0.12), value: selected)
        .help(node.name)
    }

    private var tileBackground: Color {
        if selected { return Color.accentColor.opacity(0.14) }
        if hover.isHovered { return Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.07) }
        return Color(nsColor: .controlBackgroundColor).opacity(colorScheme == .dark ? 0.55 : 0.80)
    }

    private var tileBorder: Color {
        if selected { return Color.accentColor.opacity(0.45) }
        if hover.isHovered { return Color.accentColor.opacity(0.40) }
        return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05)
    }

    private var cellBorder: Color {
        if selected { return Color.accentColor }
        if hover.isHovered { return Color.accentColor.opacity(0.30) }
        return Color.clear
    }
}

// MARK: - 系统文件图标

private enum MiniFileIcon {
    static func image(for name: String, isDirectory: Bool) -> NSImage {
        if isDirectory { return NSWorkspace.shared.icon(for: .folder) }
        let ext = (name as NSString).pathExtension.lowercased()
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return NSWorkspace.shared.icon(for: type)
        }
        return NSWorkspace.shared.icon(for: .data)
    }
}

// MARK: - 控件

private struct MiniCircleButton: View {
    let symbol: String
    let help: String
    var tint: Color? = nil
    var isActive: Bool = false
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(foreground)
                .frame(width: 32, height: 32)
                .background(Circle().fill(background))
                .overlay(Circle().strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var foreground: Color {
        if let tint { return tint }
        return isActive ? Color.accentColor : Color.primary.opacity(0.72)
    }

    private var background: Color {
        if let tint {
            return tint.opacity(isActive ? (colorScheme == .dark ? 0.28 : 0.20)
                                            : (colorScheme == .dark ? 0.16 : 0.10))
        }
        return Color.primary.opacity(isActive ? (colorScheme == .dark ? 0.16 : 0.10)
                                              : (colorScheme == .dark ? 0.12 : 0.055))
    }
}

private struct QuickPillButton: View {
    let title: String
    let symbol: String
    var isEnabled: Bool = true
    let action: () -> Void

    @Environment(\.appTheme) private var theme

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            .foregroundStyle(isEnabled ? Color.white : Color.white.opacity(0.65))
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(
                Capsule().fill(isEnabled
                    ? AnyShapeStyle(theme.primaryGradient)
                    : AnyShapeStyle(Color.secondary.opacity(0.45)))
            )
            .shadow(color: isEnabled ? theme.primaryShadow : Color.clear, radius: 5, y: 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help(title)
    }
}

/// Mini 窗口顶部没有标题栏，用一块透明的 NSView 接住拖动，把整条顶部当标题栏用。
/// 没有发生拖动的纯点击也用来取消选中，并把窗口激活。
private struct WindowDragHandle: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onClick = onClick
    }

    final class DragView: NSView {
        var onClick: (() -> Void)?

        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            let before = window?.frame.origin
            window?.performDrag(with: event)
            if let after = window?.frame.origin, let before {
                if abs(after.x - before.x) < 2, abs(after.y - before.y) < 2 {
                    onClick?()
                }
            }
        }
    }
}

/// 列表 / 图标视图里的空白区域点击：取消选中，同时让窗口保持激活、可继续操作。
private struct BlankAreaClickCatcher: NSViewRepresentable {
    let onClick: () -> Void

    func makeNSView(context: Context) -> ClickView {
        let view = ClickView()
        view.onClick = onClick
        return view
    }

    func updateNSView(_ view: ClickView, context: Context) {
        view.onClick = onClick
    }

    final class ClickView: NSView {
        var onClick: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
            onClick?()
        }
    }
}

/// Mini 窗口的毛玻璃底：关掉设置里的毛玻璃时由调用方换成不透明背景色。
struct MiniGlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blending: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blending
    }
}
