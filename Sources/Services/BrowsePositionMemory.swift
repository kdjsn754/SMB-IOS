import Foundation
import SwiftUI

/// 资源库导航栈路由：可编码持久化，重启 App 后能直接回到上次浏览的目录层级。
enum LibraryRoute: Hashable, Codable {
    case smbShares(serverID: UUID)
    case smb(serverID: UUID, share: String, path: String)
    case local(path: String)
}

/// 目录浏览位置与导航路径记忆。
///
/// 风格与 `PlaybackMemory` 保持一致：存 `UserDefaults` 的 JSON，条目少、读写全在主线程。
/// 同时记录两层状态：
/// 1. 每个目录（SMB 按 `serverID + path`，本机按 `path`）上次停留在哪个文件（`itemID` + 兜底序号 `index`）；
/// 2. 资源库当前的 `NavigationStack` 路径，重启 App 时直接回到上次浏览的目录。
@MainActor
final class BrowsePositionMemory {
    static let shared = BrowsePositionMemory()

    struct Entry: Codable, Equatable {
        var itemID: String
        var index: Int
        var updated: Date
    }

    private static let positionsKey = "browse.positions.v1"
    private static let navPathKey = "browse.navPath.v1"
    private static let limit = 400

    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadEntries()
    }

    // MARK: - 目录键

    static func smbKey(serverID: UUID, share: String, path: String) -> String {
        "smb|\(serverID.uuidString)|\(share)|\(path)"
    }

    static func localKey(path: String) -> String {
        "local|\(path)"
    }

    // MARK: - 目录内滚动位置

    /// 计算当前目录应该恢复到哪一项的 `id`。返回 `nil` 表示停在顶部即可。
    func targetItemID(for key: String, in items: [FileItem]) -> String? {
        guard !items.isEmpty, let entry = entries[key] else { return nil }
        if items.contains(where: { $0.id == entry.itemID }) {
            // 已经在最顶部第一项时不必触发滚跳
            if items.first?.id == entry.itemID { return nil }
            return entry.itemID
        }
        // 原文件若已被删除/改名，退回上次序号附近
        guard entry.index > 0 else { return nil }
        let fallbackIndex = min(entry.index, items.count - 1)
        return items[fallbackIndex].id
    }

    /// 记录当前目录浏览到的锚点项。回到最顶部（`index <= 0`）时清掉记录。
    func set(itemID: String, index: Int, for key: String) {
        if index <= 0 {
            if entries.removeValue(forKey: key) != nil {
                saveEntries()
            }
            return
        }
        let existing = entries[key]
        if existing?.itemID == itemID && existing?.index == index {
            return
        }
        entries[key] = Entry(itemID: itemID, index: index, updated: Date())
        pruneIfNeeded()
        saveEntries()
    }

    /// 删除服务器时顺带清理该服务器残留的目录记录与导航路径。
    func clearServer(_ serverID: UUID) {
        let prefix = "smb|\(serverID.uuidString)|"
        let before = entries.count
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        if entries.count != before {
            saveEntries()
        }

        let currentPath = savedNavPath()
        if currentPath.contains(where: {
            switch $0 {
            case .smbShares(let id): return id == serverID
            case .smb(let id, _, _): return id == serverID
            case .local: return false
            }
        }) {
            saveNavPath([])
        }
    }

    // MARK: - 导航栈路径

    func savedNavPath() -> [LibraryRoute] {
        guard let data = defaults.data(forKey: Self.navPathKey),
              let decoded = try? JSONDecoder().decode([LibraryRoute].self, from: data)
        else { return [] }
        return decoded
    }

    /// 过滤掉已失效的路由（例如服务器被删、本机子目录已在「文件」App 中移除），
    /// 保证重启恢复导航栈时不会落进无效页面。
    func validNavPath(servers: [SMBServer]) -> [LibraryRoute] {
        let serverIDs = Set(servers.map(\.id))
        var result: [LibraryRoute] = []

        for route in savedNavPath() {
            switch route {
            case .smbShares(let serverID):
                guard serverIDs.contains(serverID) else { return result }
                result.append(route)

            case .smb(let serverID, let share, _):
                guard serverIDs.contains(serverID), !share.isEmpty else { return result }
                result.append(route)

            case .local(let path):
                AppFolder.ensureExists()
                if path != "/" {
                    let url = LocalFileSource.url(root: AppFolder.root, path: path)
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                          isDir.boolValue
                    else { return result }
                }
                result.append(route)
            }
        }
        return result
    }

    func saveNavPath(_ path: [LibraryRoute]) {
        if path.isEmpty {
            defaults.removeObject(forKey: Self.navPathKey)
            return
        }
        guard let data = try? JSONEncoder().encode(path) else { return }
        defaults.set(data, forKey: Self.navPathKey)
    }

    // MARK: - 存储

    private func loadEntries() {
        guard let data = defaults.data(forKey: Self.positionsKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return }
        entries = decoded
    }

    private func saveEntries() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.positionsKey)
    }

    private func pruneIfNeeded() {
        guard entries.count > Self.limit else { return }
        let sorted = entries.sorted { $0.value.updated > $1.value.updated }
        entries = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.limit).map { ($0.key, $0.value) })
    }
}

/// 单个目录页的滚动位置追踪器。
///
/// **刻意不做成 `ObservableObject` / `@State` 值**：
/// 滚动过程中格子高频进出视口，如果把可见项塞进 `@State`，每一帧都会触发整个目录页
/// 连同 `LazyVGrid` 重算（卡顿元凶）。做成普通引用类型只记录状态、完全不触发 SwiftUI 刷新。
@MainActor
final class BrowseScrollTracker {
    private var visibleOrders: [String: Int] = [:]
    private(set) var hasRestored = false
    private(set) var hasUserScrolled = false
    private var isRestoring = false
    private var restoreTask: Task<Void, Never>?

    /// 某个格子进入/离开滚动视口时更新当前可见集。
    func setVisible(_ itemID: String, order: Int, isVisible: Bool) {
        if isVisible {
            visibleOrders[itemID] = order
        } else {
            visibleOrders.removeValue(forKey: itemID)
        }
    }

    func isVisible(_ itemID: String) -> Bool {
        visibleOrders[itemID] != nil
    }

    /// 当前最靠近视口顶部的可见项。
    var topVisible: (id: String, index: Int)? {
        visibleOrders
            .min(by: { $0.value < $1.value })
            .map { (id: $0.key, index: $0.value) }
    }

    /// 滚动阶段变化：只有用户真的手动滑过才记 `hasUserScrolled`，
    /// 避免刚进入页面还在顶部（尚未完成自动恢复）时把旧位置覆盖成第 0 项。
    func handleScrollPhase(_ newPhase: ScrollPhase, key: String, queryIsEmpty: Bool) {
        switch newPhase {
        case .interacting, .decelerating:
            if !isRestoring {
                hasUserScrolled = true
            }
        case .idle:
            saveIfNeeded(key: key, queryIsEmpty: queryIsEmpty)
        default:
            break
        }
    }

    /// 将当前最顶部可见项写入持久化记忆（搜索过滤态不覆盖原目录位置）。
    func saveIfNeeded(key: String, queryIsEmpty: Bool) {
        guard queryIsEmpty, hasUserScrolled, !isRestoring, let top = topVisible else { return }
        BrowsePositionMemory.shared.set(itemID: top.id, index: top.index, for: key)
    }

    /// 明确记录某一项（例如点开文件夹、点开图片/视频，或在全屏看图里翻到了某一张）。
    func recordExplicitItem(_ itemID: String, in items: [FileItem], key: String, queryIsEmpty: Bool) {
        guard queryIsEmpty, let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        BrowsePositionMemory.shared.set(itemID: itemID, index: index, for: key)
    }

    /// 切换「网格 ↔ 列表」视图前：先存当前顶部项，再重置标记让新容器自动定位到同一项。
    func prepareForLayoutSwitch(key: String, queryIsEmpty: Bool) {
        saveIfNeeded(key: key, queryIsEmpty: queryIsEmpty)
        restoreTask?.cancel()
        restoreTask = nil
        visibleOrders.removeAll()
        hasRestored = false
        hasUserScrolled = false
        isRestoring = false
    }

    /// 目录加载完毕并挂入 `ScrollView` 后，一次性恢复到上次浏览的位置。
    func restoreIfNeeded(
        key: String,
        items: [FileItem],
        queryIsEmpty: Bool,
        proxy: ScrollViewProxy
    ) {
        guard !hasRestored, queryIsEmpty, !items.isEmpty else { return }
        hasRestored = true

        guard let targetID = BrowsePositionMemory.shared.targetItemID(for: key, in: items) else {
            return
        }

        isRestoring = true
        restoreTask?.cancel()
        restoreTask = Task { @MainActor [weak self] in
            // 等一帧让 ScrollView 完成首轮布局
            await Task.yield()
            guard let self, !Task.isCancelled, !self.hasUserScrolled else {
                self?.isRestoring = false
                return
            }
            proxy.scrollTo(targetID, anchor: .top)

            // 大目录的 LazyVGrid 首轮行高估算可能略偏，60ms 后若目标仍未入屏再补一次无动画定位
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled else {
                self.isRestoring = false
                return
            }
            if !self.hasUserScrolled, !self.isVisible(targetID) {
                proxy.scrollTo(targetID, anchor: .top)
            }
            self.isRestoring = false
        }
    }

    func cancelPendingRestore() {
        restoreTask?.cancel()
        restoreTask = nil
        isRestoring = false
    }
}
