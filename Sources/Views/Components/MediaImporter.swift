import Foundation

/// 导入结果。
struct MediaImportSummary {
    var imported: Int = 0
    /// 本来就在本机文件目录里，不用再拷（用户又挑了一遍自己刚拖进来的文件）
    var skipped: Int = 0
    /// 失败项：文件名 + 原因。列表只留前几条，全量在日志里
    var failures: [(name: String, reason: String)] = []

    var total: Int { imported + skipped + failures.count }
    var failed: Int { failures.count }

    var isEmpty: Bool { total == 0 }
}

/// 把别的 App 里的图片 / 视频拷进本机文件目录。
///
/// ## 为什么是「拷文件」而不是「选目录」
///
/// iOS 26 起系统选择器**只对可写目录**放行「打开」（见 `AppFolder` 的注释），
/// 但**选单个文件不受这条限制** —— 文件选择器给的是安全作用域 URL，
/// 我们读一次、拷一份进自己的目录，就彻底和授权无关了。
/// 所以「导入」是这条链路上唯一需要系统选择器的地方，而且它是可靠的。
enum MediaImporter {
    /// 在后台把 `urls` 全部拷进 `root`。
    ///
    /// 串行拷：一次几 GB 的文件如果并发写，磁盘争抢反而更慢，进度也不好算。
    static func importFiles(_ urls: [URL], into root: URL) async -> MediaImportSummary {
        await Task.detached(priority: .userInitiated) {
            var summary = MediaImportSummary()

            for url in urls {
                // 已经在目录里：不重复拷（用户在导入面板里又挑了自己拖进来的文件）
                if AppFolder.contains(url) {
                    summary.skipped += 1
                    continue
                }

                // 外部 URL 必须开着安全作用域才读得到。返回值不能当权限判据
                // （本来就不需要作用域的 URL 也返回 false），真正的判据是拷贝有没有抛错。
                let didStart = url.startAccessingSecurityScopedResource()
                defer { if didStart { url.stopAccessingSecurityScopedResource() } }

                let name = url.lastPathComponent
                let destination = uniqueDestination(for: name, in: root)

                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    summary.imported += 1
                } catch {
                    // 空间不够 / 文件被别人占着 / 名字里有非法字符，都在这里
                    summary.failures.append((name, friendlyMessage(for: error)))
                }
            }

            return summary
        }.value
    }

    /// 重名就加序号：`a.jpg` → `a 2.jpg` → `a 3.jpg`。
    ///
    /// 不覆盖同名文件：用户可能是故意的（两个不同相册里都有 `IMG_0001.jpg`），
    /// 悄悄盖掉是最难解释的行为。
    private static func uniqueDestination(for name: String, in root: URL) -> URL {
        let candidate = root.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }

        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 2...999 {
            let next = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            let url = root.appendingPathComponent(next)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
        }
        // 极端情况（同一个名字九百多份）：挂时间戳，保证不覆盖
        let stamp = Int(Date().timeIntervalSince1970)
        let fallback = ext.isEmpty ? "\(base) \(stamp)" : "\(base) \(stamp).\(ext)"
        return root.appendingPathComponent(fallback)
    }

    private static func friendlyMessage(for error: Error) -> String {
        let ns = error as NSError
        // 259 = 没有可写空间（CocoaError.fileWriteOutOfSpace）
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
            return "手机空间不够了"
        }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileReadNoPermissionError {
            return "没有读取权限"
        }
        return ns.localizedDescription
    }
}
