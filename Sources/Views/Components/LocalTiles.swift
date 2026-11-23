import SwiftUI
import UIKit

/// 本机文件的缩略图：`QLThumbnailGenerator` 出图，出不来就显示图标。
///
/// 为什么不复用 `ThumbnailImage`：那个要 `serverID` + `SMBConnection`，整条链路
/// 都绑在 SMB 上（按序发布、闸门、后台预载）。本机文件在磁盘上，
/// 出图几乎不用等，也不需要「按序出现」那套节奏，各走一套更清楚。
@MainActor
struct LocalThumbnail: View {
    let url: URL
    let isVideo: Bool
    var cornerRadius: CGFloat = 4
    var showPlayBadge: Bool = true

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .overlay(alignment: .bottomLeading) {
                        if showPlayBadge, isVideo { playBadge }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                // 占位先站住，和相册一致：加载中也直接显示图标，不转圈 ——
                // 「转圈消失 → 图出现」会让人盯着每一格看。
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                    .overlay {
                        Image(systemName: isVideo ? "film" : "photo")
                            .font(.system(size: 20, weight: .regular))
                            .foregroundStyle(.tertiary)
                            .opacity(0.55)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .contentShape(Rectangle())
        .task(id: url) {
            image = await LocalMediaStore.shared.thumbnail(for: url, size: 160)
        }
    }

    private var playBadge: some View {
        Image(systemName: "play.fill")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(.black.opacity(0.45), in: Circle())
            .padding(5)
    }
}

/// 本机文件的格子（网格 / 列表两种形态），排版与 SMB 那条线的 `MediaTile` 一致。
@MainActor
struct LocalMediaTile: View {
    let item: FileItem
    let url: URL
    let useGrid: Bool
    /// 看图页的缩放转场命名空间：挂在缩略图上，点开时画面就从这个格子长出来。
    var zoomNamespace: Namespace.ID? = nil

    var body: some View {
        if useGrid {
            VStack(spacing: 6) {
                LocalThumbnail(url: url, isVideo: item.kind == .video)
                    .aspectRatio(TileAspect.box, contentMode: .fit)
                    .zoomSource(id: item.id, in: zoomNamespace)

                FileNameLabel(name: item.name)
                TileCaption(size: Format.bytes(item.size), date: Format.shortDate(item.modified))
            }
        } else {
            HStack(spacing: 12) {
                LocalThumbnail(
                    url: url,
                    isVideo: item.kind == .video,
                    cornerRadius: 6,
                    showPlayBadge: false
                )
                .frame(width: 56, height: 56)
                .zoomSource(id: item.id, in: zoomNamespace, cornerRadius: 6)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.name)
                        .font(.subheadline)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        if item.kind == .video {
                            Image(systemName: "play.rectangle.fill")
                        }
                        Text(Format.bytes(item.size))
                        Text("·")
                        Text(Format.shortDate(item.modified))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
    }
}
