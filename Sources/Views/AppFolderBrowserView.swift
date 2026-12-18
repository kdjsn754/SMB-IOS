import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// 「本机文件」的浏览页 —— 浏览 App 自己的 `Documents`（系统「文件」里的
/// `我的 iPhone → SMB 播放器`）。
///
/// 和 SMB 的 `BrowserView` 是并列的两条线，故意没有合成一个「多态数据源」：
/// `BrowserModel` 里那套缩略图预载、退出看图的时间窗、缩放转场时序是 1.3.x ~ 1.7.x
/// 一路调出来的，为了复用去改它，风险远大于这里重写一份。
/// 共用的只有排版组件（`FileNameLabel` / `TileCaption` / `TileAspect`）和看图 / 播放页。
///
/// 这条线**没有授权**：目录是 App 自己的，`Documents` 天然可写、不需要 bookmark，
/// 所以没有「权限失效」这种状态 —— 能出的错只有「文件真的读不出来」。
@MainActor
struct AppFolderBrowserView: View {
    var path: String = "/"

    var body: some View {
        AppDirectoryPage(path: path)
            .task {
                if path == "/" {
                    // 目录可能在升级前被清掉过（老版本会删空的 `Documents`），进来补一次
                    AppFolder.ensureExists()
                }
            }
    }
}

/// 目录页（根目录和各级子目录共用一个）。
@MainActor
private struct AppDirectoryPage: View {
    let path: String

    @StateObject private var model = AppDirectoryModel()
    /// 导入 / 删除之后目录变了：栈底的页面也靠这个重读
    @ObservedObject private var revision = AppFolderRevision.shared

    @AppStorage(SettingsKey.gridLayout) private var useGrid = true
    @AppStorage(SettingsKey.sortOrder) private var sortRaw = BrowserSort.name.rawValue

    @State private var imagePreview: ImagePreviewRequest?
    @State private var preparedVideo: PreparedLocalVideo?
    @State private var preparingItem: FileItem?
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?

    @State private var showSearch = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    /// 系统文件选择器（**选文件**，不是选目录 —— 这条在 iOS 26 上是可靠的）
    @State private var showImporter = false
    @State private var isImporting = false

    @Namespace private var zoomNamespace
    @State private var scrollTracker = BrowseScrollTracker()

    private var memoryKey: String {
        BrowsePositionMemory.localKey(path: path)
    }

    private var isQueryEmpty: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isRoot: Bool { path == "/" }

    private var title: String {
        isRoot ? "本机文件" : (path as NSString).lastPathComponent
    }

    private var currentSort: BrowserSort {
        BrowserSort(rawValue: sortRaw) ?? .name
    }

    private var visibleItems: [FileItem] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = keyword.isEmpty
            ? model.items
            : model.items.filter { $0.name.localizedCaseInsensitiveContains(keyword) }
        return currentSort.sorted(base)
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3)
    }

    private func url(for item: FileItem) -> URL {
        LocalFileSource.url(root: AppFolder.root, path: item.path)
    }

    var body: some View {
        VStack(spacing: 0) {
            if showSearch {
                searchBar
            }

            Group {
                if model.isLoading && model.items.isEmpty {
                    ProgressView("正在读取…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let message = model.errorMessage, model.items.isEmpty {
                    errorState(message)
                } else if model.items.isEmpty {
                    emptyState
                } else {
                    content
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay { importingOverlay }
        .overlay { preparingOverlay }
        .overlay(alignment: .bottom) { toastBanner }
        .pageBackground()
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar { toolbarContent }
        .task { await model.load(path: path) }
        .onChange(of: revision.value) { _ in
            Task { await model.load(path: path) }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.image, .movie],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                runImport(urls)
            case .failure(let error):
                showToast("打开文件面板失败：\(error.localizedDescription)")
            }
        }
        .fullScreenCover(item: $imagePreview) { request in
            ImageViewerView(
                items: request.items,
                startIndex: request.startIndex,
                serverID: nil,
                connection: nil,
                localURLResolver: { LocalFileSource.url(root: AppFolder.root, path: $0.path) },
                zoomNamespace: zoomNamespace,
                onIndexChange: { viewed in
                    scrollTracker.recordExplicitItem(
                        viewed.id,
                        in: visibleItems,
                        key: memoryKey,
                        queryIsEmpty: isQueryEmpty
                    )
                }
            )
        }
        .fullScreenCover(item: $preparedVideo) { video in
            // 本地直放：不探远端、不建加载器，断网也能看。
            VideoPlayerView(
                item: video.item,
                serverID: nil,
                connection: nil,
                localURL: video.url,
                playlist: [video.item]
            )
        }
        .onDisappear {
            scrollTracker.saveIfNeeded(key: memoryKey, queryIsEmpty: isQueryEmpty)
            scrollTracker.cancelPendingRestore()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            scrollTracker.saveIfNeeded(key: memoryKey, queryIsEmpty: isQueryEmpty)
        }
        .onChange(of: useGrid) { grid in
            scrollTracker.prepareForLayoutSwitch(key: memoryKey, queryIsEmpty: isQueryEmpty)
            DiagnosticsStore.shared.note(grid ? "本机文件：切换网格视图" : "本机文件：切换列表视图")
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        ScrollViewReader { proxy in
            if useGrid {
                ScrollView {
                    if visibleItems.isEmpty {
                        noMatchState
                    } else {
                        LazyVGrid(columns: gridColumns, alignment: .center, spacing: 16) {
                            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                                cell(for: item)
                                    .id(item.id)
                                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                                        scrollTracker.setVisible(item.id, order: index, isVisible: visible)
                                    }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 28)
                    }
                }
                .onScrollPhaseChange { _, newPhase in
                    scrollTracker.handleScrollPhase(newPhase, key: memoryKey, queryIsEmpty: isQueryEmpty)
                }
                .onAppear {
                    scrollTracker.restoreIfNeeded(
                        key: memoryKey,
                        items: visibleItems,
                        queryIsEmpty: isQueryEmpty,
                        proxy: proxy
                    )
                }
            } else {
                // 列表模式不用 `List`：它会自己画行底与分隔线，壁纸下会透出一层系统底色，
                // 和网格模式的边距也对不上（1.7.6 统一到自绘容器）。
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                            cell(for: item)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .id(item.id)
                                .onScrollVisibilityChange(threshold: 0.1) { visible in
                                    scrollTracker.setVisible(item.id, order: index, isVisible: visible)
                                }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
                .scrollIndicators(.hidden)
                .onScrollPhaseChange { _, newPhase in
                    scrollTracker.handleScrollPhase(newPhase, key: memoryKey, queryIsEmpty: isQueryEmpty)
                }
                .onAppear {
                    scrollTracker.restoreIfNeeded(
                        key: memoryKey,
                        items: visibleItems,
                        queryIsEmpty: isQueryEmpty,
                        proxy: proxy
                    )
                }
                .overlay {
                    if visibleItems.isEmpty {
                        noMatchState
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(for item: FileItem) -> some View {
        switch item.kind {
        case .folder:
            NavigationLink(value: LibraryRoute.local(path: item.path)) {
                FolderTile(item: item, useGrid: useGrid)
            }
            .buttonStyle(.plain)

        case .image, .video:
            // 不用 `Button`：它在滚动容器里会把「横向拖动但没滚动」也判成点击，
            // 于是「右滑返回」很容易变成「把这张图点开」。见 `TileTap`。
            LocalMediaTile(
                item: item,
                url: url(for: item),
                useGrid: useGrid,
                zoomNamespace: zoomNamespace
            )
            .tileTap { open(item) }
            .accessibilityAddTraits(.isButton)

        case .other:
            EmptyView()
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索当前文件夹", text: $query)
                .font(.system(size: 15))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 6)
    }

    private var noMatchState: some View {
        VStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text(query.isEmpty ? "没有可显示的项目" : "没有找到「\(query)」")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }

    /// 空状态。根目录这一版要**教用户怎么把文件放进来** —— 这是整个功能唯一
    /// 需要解释的地方（其余操作和浏览 NAS 完全一样）。
    @ViewBuilder
    private var emptyState: some View {
        if isRoot {
            VStack(spacing: 12) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.secondary)

                Text("这里还没有文件")
                    .font(.headline)

                Text("把图片或视频放进「文件」App 里的\n「我的 iPhone → SMB 播放器」，\n它们就会出现在这里。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)

                Button {
                    showImporter = true
                } label: {
                    Label("从其它 App 导入", systemImage: "square.and.arrow.down")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 24)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.secondary)
                Text("这个文件夹是空的")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)
            Button("重试") {
                Task { await model.load(path: path) }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var importingOverlay: some View {
        if isImporting {
            ZStack {
                Color.black.opacity(0.24).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在导入…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .frame(maxWidth: 220)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var preparingOverlay: some View {
        if let item = preparingItem {
            ZStack {
                Color.black.opacity(0.24).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在打开「\(item.name)」…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: 240)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var toastBanner: some View {
        if let toast {
            Text(toast)
                .font(.footnote)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.black.opacity(0.78), in: Capsule())
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                DiagnosticsStore.shared.note("本机文件：打开导入")
                showImporter = true
            } label: {
                Image(systemName: "square.and.arrow.down")
            }
            .accessibilityLabel("导入图片或视频")

            Button {
                DiagnosticsStore.shared.note(showSearch ? "本机文件：关闭搜索" : "本机文件：打开搜索")
                withAnimation(.easeInOut(duration: 0.18)) {
                    showSearch.toggle()
                    if showSearch {
                        searchFocused = true
                    } else {
                        query = ""
                    }
                }
            } label: {
                Image(systemName: showSearch ? "xmark" : "magnifyingglass")
            }

            Menu {
                Picker("排序方式", selection: $sortRaw) {
                    ForEach(BrowserSort.allCases) { option in
                        Label(option.title, systemImage: option.icon).tag(option.rawValue)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }

            Menu {
                Picker("显示方式", selection: $useGrid) {
                    Text("网格视图").tag(true)
                    Text("列表视图").tag(false)
                }
                Divider()
                Button {
                    Task { await model.load(path: path) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    // MARK: - 行为

    private func open(_ item: FileItem) {
        scrollTracker.recordExplicitItem(
            item.id,
            in: visibleItems,
            key: memoryKey,
            queryIsEmpty: isQueryEmpty
        )
        switch item.kind {
        case .image:
            let images = visibleItems.filter { $0.kind == .image }
            guard let index = images.firstIndex(where: { $0.id == item.id }) else { return }
            imagePreview = ImagePreviewRequest(items: images, startIndex: index)

        case .video:
            prepareAndPlay(item)

        case .folder, .other:
            break
        }
    }

    /// 视频先补一次 codec 标签（本机文件直接原地播，不拷副本，见 `LocalMediaStore.prepareVideo`）。
    private func prepareAndPlay(_ item: FileItem) {
        guard preparingItem == nil else { return }
        preparingItem = item
        let fileURL = url(for: item)

        Task {
            defer { withAnimation(.easeOut(duration: 0.15)) { preparingItem = nil } }
            do {
                let local = try await LocalMediaStore.shared.prepareVideo(at: fileURL)
                preparedVideo = PreparedLocalVideo(item: item, url: local)
            } catch {
                showToast((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
        }
    }

    /// 导入：拷进根目录（不是当前目录 —— 用户在子目录里点导入，期望的是「存到本机」，
    /// 而不是塞进一个他可能只是路过的子文件夹）。
    private func runImport(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isImporting = true

        Task {
            let summary = await MediaImporter.importFiles(urls, into: AppFolder.root)
            isImporting = false
            if summary.imported > 0 {
                // 文件进的是根目录。用 revision 通知所有活着的目录页，
                // 这样即使人在子目录里导入、返回根目录也能立刻看到（根页不会重建）。
                AppFolderRevision.shared.bump()
            }
            showToast(importMessage(summary))
        }
    }

    private func importMessage(_ summary: MediaImportSummary) -> String {
        if summary.total == 0 { return "没有可导入的文件" }
        if summary.failed == 0 {
            var text = "已导入 \(summary.imported) 个文件"
            if summary.skipped > 0 { text += "（\(summary.skipped) 个本来就在）" }
            return text
        }
        // 失败时带上第一条原因：空间不够 / 没权限，用户能自己处理
        let first = summary.failures.first.map { "\($0.name)：\($0.reason)" } ?? ""
        if summary.imported > 0 {
            return "导入 \(summary.imported) 个，\(summary.failed) 个失败\n\(first)"
        }
        return "导入失败：\(first)"
    }

    private func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { toast = message }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) { toast = nil }
        }
    }
}

// MARK: - 状态

@MainActor
private final class AppDirectoryModel: ObservableObject {
    @Published private(set) var items: [FileItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var loadingPath: String?

    func load(path: String) async {
        if isLoading && loadingPath == path { return }
        isLoading = true
        loadingPath = path
        errorMessage = nil

        // 目录枚举一定要离开主线程：几千个文件时 `contentsOfDirectory` + 逐项取属性
        // 放在主线程就是「点进目录卡死」
        let root = AppFolder.root
        do {
            let list = try await Task.detached(priority: .userInitiated) {
                try LocalFileSource.list(root: root, path: path)
            }.value
            items = list
        } catch {
            items = []
            errorMessage = "读不到这个文件夹：\(error.localizedDescription)"
        }
        isLoading = false
    }
}

private struct PreparedLocalVideo: Identifiable {
    let id = UUID()
    let item: FileItem
    let url: URL
}
