import CryptoKit
import Foundation
import QuickLookThumbnailing
import UIKit

enum LocalMediaError: LocalizedError {
    /// 读不到源文件（被删 / 正在被别的 App 写）
    case unreadable
    /// 这份视频 iOS 上没有解码器
    case undecodable(String)
    case copyFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadable:
            return "读不到这个文件，可能已经被删除或者正在被别的 App 写入。"
        case .undecodable(let detail):
            return "这个视频是 \(detail) 编码，iPhone 上没有任何播放器能解码。用电脑转成 H.264（或 HEVC 4:2:0）之后就能播。"
        case .copyFailed(let detail):
            return "把这个视频拷到 App 里失败：\(detail)"
        }
    }
}

/// 本机文件的图片 / 视频读取。
///
/// 和 SMB 的 `MediaStore` 是两套东西，故意的：
/// 那边所有路径都要经过网络、分块、取消、缓存目录；这边文件就在磁盘上，
/// 只是可能读得很慢（几百 MB 的片子、被别的 App 占着）。
@MainActor
final class LocalMediaStore {
    static let shared = LocalMediaStore()

    /// 全屏图的长边上限。6000 已经覆盖手机上 4800 万像素以内的照片原图，
    /// 再往上只是白吃内存（一张 12000×9000 解出来就是 400 MB）。
    private static let fullPixel = 6000

    /// 外部视频拷进沙盒的临时副本上限，超了从最旧的开始删
    private static let playbackLimit: Int64 = 2 * 1024 * 1024 * 1024

    private let images = NSCache<NSString, UIImage>()
    private let thumbnails = NSCache<NSString, UIImage>()
    /// 同一个文件的封面只生成一次：滚动时 `LazyVGrid` 会反复挂载同一格，
    /// 不去重就会对同一张图并发跑好几次 QuickLook。
    private var thumbnailTasks: [String: Task<UIImage?, Never>] = [:]

    private init() {
        images.countLimit = 6
        thumbnails.countLimit = 400
    }

    private var playbackDirectory: URL {
        CacheManager.shared.rootDirectory.appendingPathComponent("LocalPlayback", isDirectory: true)
    }

    // MARK: - 封面

    func cachedThumbnail(for url: URL) -> UIImage? {
        thumbnails.object(forKey: Self.key(for: url))
    }

    /// 封面走系统的 `QLThumbnailGenerator`（QuickLookThumbnailing）：
    /// 图片和视频、以及系统认识的其它格式都能出图，异步、可取消，
    /// 不用我们自己为每种格式写解码。
    func thumbnail(for url: URL, size: CGFloat) async -> UIImage? {
        let key = Self.key(for: url)
        if let hit = thumbnails.object(forKey: key) { return hit }

        let id = key as String
        if let running = thumbnailTasks[id] { return await running.value }

        let task = Task<UIImage?, Never> { [weak self] in
            let image = await Self.generateThumbnail(url: url, size: size)
            self?.thumbnailTasks[id] = nil
            if let image, !Task.isCancelled {
                self?.thumbnails.setObject(image, forKey: key)
            }
            return image
        }
        thumbnailTasks[id] = task
        return await task.value
    }

    /// 文件被删 / 导入新文件之后，把某个 URL 的缓存清掉（避免删了还在格子里）。
    func forget(_ url: URL) {
        thumbnails.removeObject(forKey: Self.key(for: url))
        images.removeObject(forKey: Self.fullKey(for: url))
    }

    // MARK: - 全屏图

    func cachedFullImage(for url: URL) -> UIImage? {
        images.object(forKey: Self.fullKey(for: url))
    }

    func fullImage(for url: URL) async -> UIImage? {
        let key = Self.fullKey(for: url)
        if let hit = images.object(forKey: key) { return hit }

        let maxPixel = Self.fullPixel
        let image = await Task.detached(priority: .userInitiated) {
            // 一定要走 ImageIO 解码，不能用 `UIImage(data:)`：那是懒解码，
            // 到上屏那一帧会在主线程解整张图，翻页直接卡一下。
            ImageDownsampler.downsample(url: url, maxPixel: maxPixel)
        }.value

        if let image, !Task.isCancelled {
            images.setObject(image, forKey: key)
        }
        return image
    }

    // MARK: - 视频

    /// 返回可以交给 `AVPlayer` 的 URL。
    ///
    /// **本机文件直接原地播**：文件本来就在 App 自己的 `Documents` 里，
    /// 不再是 1.8.x 那种「只读授权、令牌随时失效」的外部目录，没必要再拷一份到 Caches
    /// （一部 3 GB 的片子拷一份就是白占 3 GB，用户手机空间不值这个钱）。
    /// 唯一要做的是补 `hev1 → hvc1` 这 4 个字节 —— 不改的话 Apple 的解复用器不认，
    /// 下载好的片子照样黑屏（1.6.4 的教训）。改的是 App 自己目录里的文件，
    /// 顺手让它以后在系统播放器里也能播，是纯收益。
    ///
    /// 只有落在 App 目录**外面**的文件才走老的「拷一份到沙盒」路径。
    func prepareVideo(at url: URL) async throws -> URL {
        if AppFolder.contains(url) {
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw LocalMediaError.unreadable
            }
            let detail = await Task.detached(priority: .userInitiated) { () -> String in
                guard let tag = MP4CodecTag.ensureLocalTag(at: url),
                      tag.probe.isUndecodableOnIOS else { return "" }
                return tag.probe.unsupportedDescription
            }.value
            if !detail.isEmpty { throw LocalMediaError.undecodable(detail) }
            return url
        }

        let destination = playbackDestination(for: url)
        // 命中判据必须带上源文件大小：进程被杀会留下半截副本，
        // 只看「文件存在且非空」会把截断的文件当成好的，播的时候才报打不开。
        let sourceSize = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        if let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
           let number = attributes[.size] as? NSNumber,
           number.int64Value > 0,
           sourceSize == 0 || number.int64Value == sourceSize {
            return destination
        }

        let directory = playbackDirectory
        let undecodableDetail = try await Task.detached(priority: .userInitiated) { () async throws -> String in
            let manager = FileManager.default
            try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
            try? manager.removeItem(at: destination)
            guard manager.isReadableFile(atPath: url.path) else { throw LocalMediaError.unreadable }
            do {
                try manager.copyItem(at: url, to: destination)
            } catch {
                throw LocalMediaError.copyFailed(error.localizedDescription)
            }
            guard let tag = MP4CodecTag.ensureLocalTag(at: destination),
                  tag.probe.isUndecodableOnIOS else { return "" }
            return tag.probe.unsupportedDescription
        }.value

        if !undecodableDetail.isEmpty {
            try? FileManager.default.removeItem(at: destination)
            throw LocalMediaError.undecodable(undecodableDetail)
        }

        prunePlaybackCache(keeping: destination)
        return destination
    }

    // MARK: - 私有

    private static func generateThumbnail(url: URL, size: CGFloat) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: size, height: size),
            scale: 3,
            representationTypes: .thumbnail
        )
        // 用 `uiImage` 而不是 `cgImage`：后者在 SDK 里是非可选的 `CGImage`，
        // 写成可选绑定编不过；而且 `uiImage` 已经带上了正确的 scale。
        if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
            return representation.uiImage
        }
        // QuickLook 不认识的格式（少见）退回 ImageIO 直接缩
        let pixel = Int(size * 3)
        return await Task.detached(priority: .utility) {
            ImageDownsampler.downsample(url: url, maxPixel: pixel)
        }.value
    }

    private func playbackDestination(for url: URL) -> URL {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        let stamp = Int64(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        let raw = "\(url.path)|\(size)|\(stamp)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let name = digest.map { String(format: "%02x", Int($0)) }.joined()
        // 保留原扩展名：`.mkv` / `.mov` 换成 `.mp4` 不会让 AVPlayer 变通，
        // 反而会让「打不开」的原因更难看出来。
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        return playbackDirectory
            .appendingPathComponent(name)
            .appendingPathExtension(ext)
    }

    /// 临时副本控制在 2 GB 以内。`Caches` 本来就可以被系统清掉，这里再自己收一遍。
    /// `keeping` 是刚准备出来的那份，永远不删。
    private func prunePlaybackCache(keeping: URL) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(
            at: playbackDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let size = Int64(values.fileSize ?? 0)
            total += size
            entries.append((file, size, values.contentModificationDate ?? .distantPast))
        }
        guard total > Self.playbackLimit else { return }

        for entry in entries.sorted(by: { $0.date < $1.date }) {
            if entry.url.standardizedFileURL == keeping.standardizedFileURL { continue }
            try? manager.removeItem(at: entry.url)
            total -= entry.size
            if total <= Self.playbackLimit { break }
        }
    }

    private static func key(for url: URL) -> NSString {
        "thumb|\(url.path)" as NSString
    }

    private static func fullKey(for url: URL) -> NSString {
        "full|\(url.path)" as NSString
    }
}
