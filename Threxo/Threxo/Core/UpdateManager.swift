import AppKit
import Combine
import CryptoKit
import Foundation
import Security

// MARK: - 版本号

/// 语义化版本：核心数字段 + 可选的预发布标识（如 `1.1.1-preview.2`）。
struct AppVersion: Equatable, Comparable {
    let core: [Int]
    let prerelease: [String]

    var isPrerelease: Bool { !prerelease.isEmpty }

    init?(raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        guard !text.isEmpty else { return nil }
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        var numbers: [Int] = []
        for piece in parts[0].split(separator: ".") {
            let digits = piece.prefix { $0.isNumber }
            guard let value = Int(digits) else { return nil }
            numbers.append(value)
        }
        guard !numbers.isEmpty else { return nil }
        core = numbers
        if parts.count > 1 {
            prerelease = parts[1].split(separator: ".").map(String.init)
        } else {
            prerelease = []
        }
    }

    init(core: [Int], prerelease: [String] = []) {
        self.core = core
        self.prerelease = prerelease
    }

    func compareCore(to other: AppVersion) -> ComparisonResult {
        let count = max(core.count, other.core.count)
        for index in 0..<count {
            let lhs = index < core.count ? core[index] : 0
            let rhs = index < other.core.count ? other.core[index] : 0
            if lhs != rhs {
                return lhs < rhs ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }

    func compare(to other: AppVersion) -> ComparisonResult {
        let coreResult = compareCore(to: other)
        if coreResult != .orderedSame { return coreResult }
        return Self.comparePrerelease(prerelease, other.prerelease)
    }

    private static func comparePrerelease(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        if lhs.isEmpty && rhs.isEmpty { return .orderedSame }
        if lhs.isEmpty { return .orderedDescending }
        if rhs.isEmpty { return .orderedAscending }
        let count = min(lhs.count, rhs.count)
        for index in 0..<count {
            let a = lhs[index]
            let b = rhs[index]
            if a == b { continue }
            let aNumber = Int(a)
            let bNumber = Int(b)
            if let aNumber, let bNumber {
                return aNumber < bNumber ? .orderedAscending : .orderedDescending
            }
            if aNumber != nil { return .orderedAscending }
            if bNumber != nil { return .orderedDescending }
            return a < b ? .orderedAscending : .orderedDescending
        }
        if lhs.count == rhs.count { return .orderedSame }
        return lhs.count < rhs.count ? .orderedAscending : .orderedDescending
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.compare(to: rhs) == .orderedAscending
    }
}

struct InstalledVersion {
    let displayVersion: String
    let build: Int
    let version: AppVersion
    let isPreviewChannel: Bool

    var label: String {
        String(format: L("%@（build %d）"), displayVersion, build)
    }

    static func current() -> InstalledVersion {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let buildString = info["CFBundleVersion"] as? String ?? "0"
        let channel = (info["ThrexoChannel"] as? String ?? "").lowercased()
        return InstalledVersion(
            displayVersion: short,
            build: Int(buildString) ?? 0,
            version: AppVersion(raw: short) ?? AppVersion(core: [0, 0, 0]),
            isPreviewChannel: channel == "preview"
        )
    }
}

// MARK: - 更新信息

struct UpdateRelease: Equatable {
    let tagName: String
    let versionText: String
    let version: AppVersion
    let build: Int?
    let notes: String
    let assetName: String
    let assetURL: URL
    let assetSize: Int64
    let sha256: String?

    var displayName: String {
        if let build {
            return String(format: L("%@（build %d）"), versionText, build)
        }
        return versionText
    }
}

enum UpdateStatus: Equatable {
    case idle
    case checking
    case upToDate
    case available(UpdateRelease)
    case downloading(UpdateRelease)
    case verifying
    case installing
    case failed(String)
}

enum UpdateError: LocalizedError {
    case invalidFeed
    case network(String)
    case missingAsset
    case missingChecksum
    case downloadFailed(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch
    case mountFailed(String)
    case appNotFound
    case notWritable(String)
    case translocated
    case invalidApp(String)
    case signatureFailed(String)
    case notNewer(String)
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFeed:
            return L("更新地址无效。")
        case .network(let message):
            return message
        case .missingAsset:
            return L("这个版本没有可下载的 macOS 安装包。")
        case .missingChecksum:
            return L("发布资产缺少 SHA-256 校验值，已取消安装。")
        case .downloadFailed(let message):
            return String(format: L("下载安装包失败：%@"), message)
        case .sizeMismatch(let expected, let actual):
            return String(format: L("安装包大小不一致（应为 %lld 字节，实际 %lld 字节），已取消安装。"), expected, actual)
        case .checksumMismatch:
            return L("安装包校验失败（SHA-256 不一致），已取消安装。")
        case .mountFailed(let message):
            return message.isEmpty ? L("无法打开下载的安装包。") : String(format: L("无法打开下载的安装包：%@"), message)
        case .appNotFound:
            return L("安装包里没有找到 Threxo.app。")
        case .notWritable(let path):
            return String(format: L("无法写入应用所在目录（%@）。请把千梭移到「应用程序」后重试。"), path)
        case .translocated:
            return L("当前千梭从临时位置运行，无法直接更新。请把 App 拖到「应用程序」后重试。")
        case .invalidApp(let message):
            return message
        case .signatureFailed(let message):
            return message.isEmpty ? L("新版本的代码签名校验失败。") : String(format: L("新版本的代码签名校验失败：%@"), message)
        case .notNewer(let message):
            return message
        case .installFailed(let message):
            return message.isEmpty ? L("替换旧版本失败，现有安装未受影响。") : String(format: L("替换旧版本失败：%@"), message)
        }
    }
}

// MARK: - 更新管理器

@MainActor
final class UpdateManager: ObservableObject {
    static let shared = UpdateManager()

    @Published private(set) var status: UpdateStatus = .idle

    private let defaults = UserDefaults.standard
    private let lastCheckKey = "threxo.update.lastCheckAt"
    private var activeTask: Task<Void, Never>?

    private var isBusy: Bool {
        switch status {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    // MARK: 入口

    /// 启动后自动检查。24 小时内只查一次；关闭自动检查时不发任何请求。
    func autoCheckIfNeeded() {
        guard SettingsStore.shared.autoCheckUpdates else { return }
        guard !isBusy else { return }
        // 测试入口允许绕过 24 小时节流。
        let isTestFeed = ProcessInfo.processInfo.environment["THREXO_UPDATE_FEED_URL"] != nil
        if !isTestFeed,
           let last = defaults.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(last) < 24 * 60 * 60 {
            return
        }
        performCheck(userInitiated: false)
    }

    /// 手动点「检查更新」或菜单项。
    func checkForUpdates() {
        guard !isBusy else { return }
        performCheck(userInitiated: true)
    }

    /// 安装当前已发现的新版本（设置页按钮直接调用）。
    func installAvailableUpdate() {
        if case .available(let release) = status {
            install(release)
        }
    }

    // MARK: 检查

    private enum CheckOutcome {
        case upToDate(InstalledVersion)
        case available(UpdateRelease, InstalledVersion)
    }

    private func performCheck(userInitiated: Bool) {
        activeTask?.cancel()
        status = .checking
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await Self.latestRelease()
                guard !Task.isCancelled else { return }
                self.defaults.set(Date(), forKey: self.lastCheckKey)
                switch outcome {
                case .upToDate(let current):
                    appDbg("update check: up to date \(current.label)")
                    self.status = .upToDate
                    if userInitiated {
                        self.presentUpToDate(current)
                    }
                case .available(let release, let current):
                    appDbg("update check: available \(release.tagName) build=\(release.build ?? -1)")
                    self.status = .available(release)
                    self.presentUpdatePrompt(release, current: current)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = Self.userFacingMessage(error)
                appDbg("update check failed: \(message)")
                self.status = .failed(message)
                if userInitiated {
                    self.presentError(title: L("检查更新失败"), message: message)
                }
            }
        }
    }

    private static func latestRelease() async throws -> CheckOutcome {
        let current = InstalledVersion.current()
        let feed = ProcessInfo.processInfo.environment["THREXO_UPDATE_FEED_URL"]
            ?? "https://api.github.com/repos/qujunxian/Threxo/releases?per_page=30"
        guard let url = URL(string: feed) else { throw UpdateError.invalidFeed }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Threxo/\(current.displayVersion) (\(current.build))", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError {
            throw UpdateError.network(friendlyNetworkMessage(error))
        } catch {
            throw UpdateError.network(String(format: L("网络请求失败：%@"), error.localizedDescription))
        }

        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.network(L("服务器返回了无效响应。"))
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 403 || http.statusCode == 429 {
                throw UpdateError.network(L("请求过于频繁或已被限流，请稍后再试。"))
            }
            throw UpdateError.network(String(format: L("服务器返回错误（%d）。"), http.statusCode))
        }

        let releases: [GitHubRelease]
        do {
            releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        } catch {
            throw UpdateError.network(L("无法解析更新信息，请稍后重试。"))
        }

        let candidates = releases.compactMap {
            makeRelease(from: $0, isPreviewChannel: current.isPreviewChannel)
        }
        guard let candidate = candidates.sorted(by: { isNewerRelease($0, than: $1) }).first else {
            return .upToDate(current)
        }
        if isNewer(candidate: candidate, than: current) {
            return .available(candidate, current)
        }
        return .upToDate(current)
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let browserDownloadURL: URL
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name, size, digest
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let prerelease: Bool
        let draft: Bool
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name, body, prerelease, draft, assets
        }
    }

    private static func makeRelease(from release: GitHubRelease, isPreviewChannel: Bool) -> UpdateRelease? {
        guard !release.draft else { return nil }
        guard let version = AppVersion(raw: release.tagName) else { return nil }
        if !isPreviewChannel, release.prerelease || version.isPrerelease { return nil }

        let dmgAssets = release.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        guard let asset = dmgAssets.first(where: { $0.name.lowercased().contains("universal") }) ?? dmgAssets.first else {
            return nil
        }

        var cleanTag = release.tagName
        if cleanTag.hasPrefix("v") || cleanTag.hasPrefix("V") { cleanTag.removeFirst() }
        let build = parseBuild(from: release.body)
            ?? parseBuild(from: release.name)
            ?? parseBuild(from: cleanTag)
            ?? parseBuild(from: asset.name)
        return UpdateRelease(
            tagName: release.tagName,
            versionText: cleanTag,
            version: version,
            build: build,
            notes: release.body ?? "",
            assetName: asset.name,
            assetURL: asset.browserDownloadURL,
            assetSize: asset.size,
            sha256: parseDigest(asset.digest)
        )
    }

    private static func parseBuild(from text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        let pattern = "(?i)(?:build|构建)\\s*[:=]?\\s*(\\d+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges >= 2,
              let numberRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[numberRange])
    }

    private static func parseDigest(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex: String
        if trimmed.lowercased().hasPrefix("sha256:") {
            hex = String(trimmed.dropFirst(7))
        } else {
            hex = trimmed
        }
        return hex.count == 64 && hex.allSatisfy(\.isHexDigit) ? hex.lowercased() : nil
    }

    private static func isNewerRelease(_ lhs: UpdateRelease, than rhs: UpdateRelease) -> Bool {
        let coreResult = lhs.version.compareCore(to: rhs.version)
        if coreResult != .orderedSame { return coreResult == .orderedDescending }
        let lhsBuild = lhs.build ?? 0
        let rhsBuild = rhs.build ?? 0
        if lhsBuild != rhsBuild { return lhsBuild > rhsBuild }
        return lhs.version.compare(to: rhs.version) == .orderedDescending
    }

    private static func isNewer(candidate: UpdateRelease, than current: InstalledVersion) -> Bool {
        let coreResult = candidate.version.compareCore(to: current.version)
        if coreResult != .orderedSame { return coreResult == .orderedDescending }
        if let build = candidate.build {
            return build > current.build
        }
        return candidate.version.compare(to: current.version) == .orderedDescending
    }

    private static func isNewer(version: AppVersion, build: Int, than current: InstalledVersion) -> Bool {
        let coreResult = version.compareCore(to: current.version)
        if coreResult != .orderedSame { return coreResult == .orderedDescending }
        if build != current.build { return build > current.build }
        return version.compare(to: current.version) == .orderedDescending
    }

    // MARK: 弹窗

    private func presentUpdatePrompt(_ release: UpdateRelease, current: InstalledVersion) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["THREXO_UPDATE_AUTO_INSTALL"] == "1" {
            appDbg("update auto install \(release.tagName)")
            install(release)
            return
        }
        #endif

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(format: L("发现新版本 %@"), release.displayName)
        alert.informativeText = String(
            format: L("当前版本为 %@。是否下载并安装？安装完成后千梭会自动重启。"),
            current.label
        )
        alert.addButton(withTitle: L("下载并安装"))
        alert.addButton(withTitle: L("稍后"))
        let notes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            alert.accessoryView = Self.notesView(notes)
        }
        if alert.runModal() == .alertFirstButtonReturn {
            install(release)
        }
    }

    private func presentUpToDate(_ current: InstalledVersion) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L("已是最新版本")
        alert.informativeText = String(format: L("当前版本 %@ 已是线上最新版本。"), current.label)
        alert.addButton(withTitle: L("好"))
        alert.runModal()
    }

    private func presentError(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: L("好"))
        alert.runModal()
    }

    private static func notesView(_ notes: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 160))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 11)
        textView.string = notes
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        return scroll
    }

    // MARK: 下载与安装

    private func install(_ release: UpdateRelease) {
        guard !isBusy else { return }
        appDbg("update install begin \(release.tagName)")
        status = .downloading(release)
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.performInstall(release)
            } catch {
                guard !Task.isCancelled else { return }
                let message = Self.userFacingMessage(error)
                appDbg("update install failed: \(message)")
                self.status = .failed(message)
                self.presentError(title: L("更新失败"), message: message)
            }
        }
    }

    private func performInstall(_ release: UpdateRelease) async throws {
        let fm = FileManager.default
        let current = InstalledVersion.current()
        let currentApp = Bundle.main.bundleURL

        if currentApp.path.contains("/AppTranslocation/") { throw UpdateError.translocated }
        let parent = currentApp.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else {
            throw UpdateError.notWritable(parent.path)
        }
        guard let expectedHash = release.sha256 else { throw UpdateError.missingChecksum }

        let workDir = fm.temporaryDirectory.appendingPathComponent("threxo-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        var stagingDir: URL?
        var mountedDir: URL?

        do {
            // 1. 下载安装包
            let dmgURL = workDir.appendingPathComponent("update.dmg")
            let tempURL: URL
            let response: URLResponse
            do {
                (tempURL, response) = try await URLSession.shared.download(from: release.assetURL)
            } catch let error as URLError {
                throw UpdateError.network(Self.friendlyNetworkMessage(error))
            } catch {
                throw UpdateError.network(String(format: L("下载失败：%@"), error.localizedDescription))
            }
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(statusCode) else {
                throw UpdateError.downloadFailed(String(format: L("服务器返回错误（%d）。"), statusCode))
            }
            try fm.moveItem(at: tempURL, to: dmgURL)

            // 2. 校验大小与 SHA-256
            status = .verifying
            let attributes = try fm.attributesOfItem(atPath: dmgURL.path)
            let actualSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            if release.assetSize > 0, actualSize != release.assetSize {
                throw UpdateError.sizeMismatch(expected: release.assetSize, actual: actualSize)
            }
            let actualHash = try Self.sha256Hex(of: dmgURL)
            guard actualHash == expectedHash else { throw UpdateError.checksumMismatch }

            // 3. 只读挂载 DMG
            let mountDir = workDir.appendingPathComponent("mnt", isDirectory: true)
            try fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
            let attach = try Self.runProcess(
                "/usr/bin/hdiutil",
                ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountDir.path, dmgURL.path]
            )
            guard attach.code == 0 else {
                throw UpdateError.mountFailed(attach.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            mountedDir = mountDir

            // 4. 从挂载卷里找到 Threxo.app
            let mountedItems = try fm.contentsOfDirectory(at: mountDir, includingPropertiesForKeys: nil)
            guard let sourceApp = mountedItems.first(where: { $0.lastPathComponent == "Threxo.app" })
                ?? mountedItems.first(where: { $0.pathExtension == "app" }) else {
                throw UpdateError.appNotFound
            }

            // 5. 复制到原 App 同级的暂存目录，不动现有安装
            let stage = parent.appendingPathComponent(".threxo-update-\(UUID().uuidString)", isDirectory: true)
            do {
                try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            } catch {
                throw UpdateError.notWritable(parent.path)
            }
            stagingDir = stage
            let stagedApp = stage.appendingPathComponent("Threxo.app")
            let copy = try Self.runProcess("/usr/bin/ditto", [sourceApp.path, stagedApp.path])
            guard copy.code == 0 else {
                throw UpdateError.installFailed(copy.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            // 6. 校验签名、Bundle ID 与版本号
            try Self.verifyStagedApp(stagedApp, currentApp: currentApp, current: current)

            // 7. 清理挂载与下载目录，启动替换脚本并退出当前进程
            appDbg("update verified: \(release.versionText) build=\(release.build ?? -1)")
            if let dir = mountedDir {
                Self.detach(dir)
                mountedDir = nil
            }
            try? fm.removeItem(at: workDir)

            status = .installing
            try Self.scheduleReplace(currentApp: currentApp, stagedApp: stagedApp, stagingDir: stage)
            stagingDir = nil
            appDbg("update replace scheduled, terminating")
            NSApp.terminate(nil)
        } catch {
            if let dir = mountedDir { Self.detach(dir) }
            if let dir = stagingDir { try? fm.removeItem(at: dir) }
            try? fm.removeItem(at: workDir)
            throw error
        }
    }

    private static func verifyStagedApp(_ stagedApp: URL, currentApp: URL, current: InstalledVersion) throws {
        guard let info = Bundle(path: stagedApp.path)?.infoDictionary else {
            throw UpdateError.invalidApp(L("无法读取新版本的版本信息。"))
        }
        let bundleID = info["CFBundleIdentifier"] as? String ?? ""
        guard bundleID == Bundle.main.bundleIdentifier else {
            throw UpdateError.invalidApp(String(format: L("安装包不是千梭（标识为 %@）。"), bundleID))
        }
        let versionText = info["CFBundleShortVersionString"] as? String ?? ""
        let buildText = info["CFBundleVersion"] as? String ?? ""
        guard let version = AppVersion(raw: versionText), let build = Int(buildText) else {
            throw UpdateError.invalidApp(L("安装包版本信息不完整。"))
        }
        guard isNewer(version: version, build: build, than: current) else {
            let stagedLabel = String(format: L("%@（build %d）"), versionText, build)
            throw UpdateError.notNewer(String(format: L("安装包版本为 %@，并不比当前版本新，已取消安装。"), stagedLabel))
        }

        let verify = try runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", "--verbose=2", stagedApp.path])
        guard verify.code == 0 else {
            throw UpdateError.signatureFailed(verify.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let stagedIdentity = try signingIdentity(at: stagedApp)
        let currentIdentity = try signingIdentity(at: currentApp)
        guard stagedIdentity.identifier == currentIdentity.identifier else {
            throw UpdateError.signatureFailed(L("新版本的签名标识与当前版本不一致。"))
        }
        if let team = currentIdentity.team, stagedIdentity.team != team {
            throw UpdateError.signatureFailed(L("新版本的开发者团队与当前版本不一致。"))
        }
    }

    private static func signingIdentity(at app: URL) throws -> (identifier: String, team: String?) {
        var staticCode: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(app as CFURL, [], &staticCode)
        guard status == errSecSuccess, let code = staticCode else {
            throw UpdateError.signatureFailed(L("无法读取代码签名。"))
        }
        var information: CFDictionary?
        status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        guard status == errSecSuccess, let dictionary = information as? [String: Any] else {
            throw UpdateError.signatureFailed(L("无法读取签名信息。"))
        }
        let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String ?? ""
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        return (identifier, team)
    }

    private static func scheduleReplace(currentApp: URL, stagedApp: URL, stagingDir: URL) throws {
        let scriptURL = stagingDir.appendingPathComponent("apply-update.sh")
        let script = """
        #!/bin/sh
        set -e
        APP="$1"
        STAGED="$2"
        STAGE_DIR="$3"
        PID="$4"
        BACKUP="${APP}.threxo-old"
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          i=$((i + 1))
          if [ "$i" -ge 200 ]; then
            exit 1
          fi
          sleep 0.1
        done
        rm -rf "$BACKUP"
        if mv "$APP" "$BACKUP"; then
          if mv "$STAGED" "$APP"; then
            rm -rf "$BACKUP"
            rm -rf "$STAGE_DIR"
            sleep 0.3
            open "$APP"
            exit 0
          else
            mv "$BACKUP" "$APP" 2>/dev/null || true
          fi
        fi
        rm -rf "$STAGE_DIR"
        open "$APP" 2>/dev/null || true
        exit 1
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = [
            "/bin/sh", scriptURL.path,
            currentApp.path, stagedApp.path, stagingDir.path,
            String(ProcessInfo.processInfo.processIdentifier),
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UpdateError.installFailed(error.localizedDescription)
        }
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func runProcess(_ executable: String, _ arguments: [String]) throws -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw UpdateError.installFailed(error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    private static func detach(_ mountDir: URL) {
        let first = try? runProcess("/usr/bin/hdiutil", ["detach", mountDir.path])
        if first?.code != 0 {
            _ = try? runProcess("/usr/bin/hdiutil", ["detach", mountDir.path, "-force"])
        }
    }

    private static func friendlyNetworkMessage(_ error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return L("网络不可用，请检查网络连接后重试。")
        case .timedOut:
            return L("连接超时，请检查网络后重试。")
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
            return L("无法连接更新服务器，请检查网络后重试。")
        default:
            return String(format: L("网络请求失败：%@"), error.localizedDescription)
        }
    }

    private static func userFacingMessage(_ error: Error) -> String {
        if let updateError = error as? UpdateError {
            return updateError.errorDescription ?? updateError.localizedDescription
        }
        if let urlError = error as? URLError {
            return friendlyNetworkMessage(urlError)
        }
        return error.localizedDescription
    }
}
