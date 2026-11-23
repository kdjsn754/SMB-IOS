import Combine
import Foundation

/// App 自己的「本机文件」目录 —— 就是沙盒里的 `Documents`。
///
/// ## 为什么是这里，而不是让用户用系统文件夹选择器挑一个
///
/// 1.8.0 ~ 1.8.2 走过「让用户随便选一个系统目录」的路，三版都失败，原因有两条，
/// 都是 Apple 官方确认的：
/// 1. iOS 26 起，系统文件夹选择器**只对你能写入的目录**放行「打开」，其余目录点了
///    是一个空动作 —— 连 `didPickDocumentsAt` 都不回调（DTS 原话 "we're only enabling
///    Open in directories you can write to"，FB20997701）；
/// 2. 「我的 iPhone」下看到的那些文件夹并不在同一个真实目录里，而是各家 App 的容器
///    拼在一起展示的，我们看不到别人的（developer.apple.com/forums/thread/797476）。
///
/// 而 App 自己的 `Documents`：
/// - **天然可写**，不需要任何授权；
/// - **不需要 bookmark**，不会因为重启、覆盖安装、改名而失效（1.8.x 那套
///   security-scoped bookmark 的失效问题在这里根本不存在）；
/// - 配合 `Info.plist` 里的 `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`，
///   它会直接出现在系统「文件」App 的「我的 iPhone」下面 —— 用户把图片 / 视频拖进来即可。
///
/// 所以这条链路里**没有授权、没有令牌、没有权限失效**，能出的错只剩「文件真的读不出来」。
enum AppFolder {
    /// 根目录：`Documents`。
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// 启动时调一次，保证目录存在。
    ///
    /// 必须是**真的存在**：`UIFileSharingEnabled` 只把存在的目录展示给「文件」App，
    /// 目录被删掉之后用户在「我的 iPhone」下就找不到它了（历史上 `DiagnosticsStore`
    /// 会在 `Documents` 为空时把它整个删掉，见那边的注释）。
    @discardableResult
    static func ensureExists() -> Bool {
        let url = root
        if FileManager.default.fileExists(atPath: url.path) { return true }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// 这个 URL 是不是就在本机文件目录里。
    ///
    /// 导入时用它判断「本来就是我的文件」：用户从「文件」App 里挑的如果已经在这个目录下
    /// （比如他刚拖进来、又从导入面板里选了一遍），不必再拷一份出来。
    static func contains(_ url: URL) -> Bool {
        // 两边都解析软链：iOS 上 `/var` 是 `/private/var` 的软链，
        // 系统选择器给回来的 URL 和 `urls(for:)` 拿到的前缀不一定写成同一种形式。
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    /// 还能写多少字节（导入前先告诉用户装不装得下，比拷到一半失败友好）。
    /// 拿不到就返回 nil —— 这个数字只是提示，不影响流程。
    static func freeSpace() -> Int64? {
        let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

/// 本机文件目录的「变了吗」计数。
///
/// 各层目录页都观察它：导入完成后 bump 一次，栈底的根页即使没被重新创建也会重读目录。
/// 不这么做的话，用户在子目录里点导入、返回根目录，会看到「什么都没发生」——
/// 文件其实进去了，只是根页的 `@State` 还停在上次的列表。
@MainActor
final class AppFolderRevision: ObservableObject {
    static let shared = AppFolderRevision()

    @Published private(set) var value = 0

    func bump() {
        value &+= 1
    }
}
