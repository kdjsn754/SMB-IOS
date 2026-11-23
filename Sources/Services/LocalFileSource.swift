import Foundation

/// 本机文件目录的枚举。
///
/// 和 SMB 那条链路（`SMBConnection.listDirectory`）保持同一套 `FileItem`：
/// 网格、列表、排序、看图页全都能直接复用，不用为本地另造一套模型。
enum LocalFileSource {
    private static let keys: [URLResourceKey] = [
        .isDirectoryKey,
        .isSymbolicLinkKey,
        .isPackageKey,
        .isHiddenKey,
        .fileSizeKey,
        .contentModificationDateKey
    ]

    /// 列一个目录（只返回「文件夹 + 图片 + 视频」，其他后缀在这里就是噪音）。
    ///
    /// 必须在后台线程调用：目录里可能塞了几千个文件，一次 `contentsOfDirectory` 加上
    /// 逐项取属性，放在主线程就是「点进目录卡死」。
    /// 传 `root` 而不是整个 store：枚举要在后台跑，`URL` 本身就是 Sendable，
    /// 不用把 `@MainActor` 的约束带进 `Task.detached`。
    static func list(root: URL, path: String) throws -> [FileItem] {
        let directory = url(root: root, path: path)
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        var items: [FileItem] = []
        items.reserveCapacity(urls.count)

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            // 软链接可能指向目录树外面，跳过最稳
            if values.isSymbolicLink == true { continue }
            if values.isHidden == true { continue }

            let isDirectory = values.isDirectory ?? false
            // 包（`.photoslibrary` 这类）系统当成单个文件，不能当目录展开
            if isDirectory && values.isPackage == true { continue }

            let name = url.lastPathComponent
            let parent = path.hasSuffix("/") ? String(path.dropLast()) : path
            let item = FileItem(
                name: name,
                path: parent.isEmpty ? "/\(name)" : "\(parent)/\(name)",
                isDirectory: isDirectory,
                size: Int64(values.fileSize ?? 0),
                modified: values.contentModificationDate
            )
            guard item.kind != .other else { continue }
            items.append(item)
        }

        return items
    }

    static func url(root: URL, path: String) -> URL {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard !trimmed.isEmpty else { return root }
        return root.appendingPathComponent(trimmed)
    }
}
