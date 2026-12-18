import SwiftUI

/// 服务器共享目录列表页：当添加服务器时未指定固定共享名，点进服务器即进入此页，
/// 自动通过 SMB `listShares` 列出该服务器下的所有可见共享目录。
@MainActor
struct ShareListView: View {
    @EnvironmentObject private var app: AppModel

    let server: SMBServer

    @State private var shares: [SMBShare] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading && shares.isEmpty {
                ProgressView("正在获取共享列表…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = errorMessage, shares.isEmpty {
                errorState(message)
            } else if shares.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(shares) { share in
                            NavigationLink(
                                value: LibraryRoute.smb(
                                    serverID: server.id,
                                    share: share.name,
                                    path: "/"
                                )
                            ) {
                                shareCard(share)
                            }
                            .buttonStyle(ShareCardButtonStyle())
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                    .padding(.bottom, 28)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pageBackground()
        .navigationTitle(server.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await load(force: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
        .task {
            await load(force: false)
        }
    }

    private func shareCard(_ share: SMBShare) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "folder.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 48, height: 48)
                .background(
                    Color.accentColor.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(share.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(share.comment.isEmpty ? "\(server.host)/\(share.name)" : share.comment)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .appCardSurface()
        .contentShape(RoundedRectangle(cornerRadius: AppSurfaces.cardRadius, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.questionmark")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("没有找到可见的共享目录")
                .foregroundStyle(.secondary)
            Button("重新获取") {
                Task { await load(force: true) }
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                Task { await load(force: true) }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func load(force: Bool) async {
        if isLoading { return }
        if !force, !shares.isEmpty { return }
        isLoading = true
        errorMessage = nil
        DiagnosticsStore.shared.note("读取共享列表 \(server.host)")
        let password = CredentialStore.password(for: server.id)
        do {
            let list = try await SMBConnection.listShares(server: server, password: password)
            shares = list
            app.markConnected(server)
        } catch {
            if shares.isEmpty {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        isLoading = false
    }
}

private struct ShareCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
