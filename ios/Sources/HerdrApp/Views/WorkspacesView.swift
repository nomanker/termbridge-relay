import SwiftUI

struct WorkspacesView: View {
    @ObservedObject var controller: AppController

    private var relayDisplay: String {
        if !controller.discovery.relayName.isEmpty { return controller.discovery.relayName }
        let urlStr = controller.discovery.resolvedRelayUrl.isEmpty ? controller.config.relayUrl : controller.discovery.resolvedRelayUrl
        return URL(string: urlStr)?.host ?? "Relay"
    }

    private var statusColor: Color {
        switch controller.discovery.connectionState {
        case .connected: return HerdrColors.green
        case .connecting: return HerdrColors.amber
        case .error: return HerdrColors.red
        case .disconnected: return HerdrColors.textSecondary
        }
    }

    private var statusText: String {
        let prefix = controller.config.displayProfileName
        switch controller.discovery.connectionState {
        case .connected: return "\(prefix) · \(relayDisplay)"
        case .connecting:
            if let err = controller.discovery.error, !err.isEmpty {
                return "\(prefix) · 重连中 (\(err))"
            }
            return controller.config.usesDynamicDiscovery ? "\(prefix) · 正在解析地址..." : "\(prefix) · 正在连接..."
        case .error: return "\(prefix) · \(controller.discovery.error ?? "连接错误")"
        case .disconnected: return "\(prefix) · 未连接"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().background(HerdrColors.border)

            if controller.profiles.count > 1 {
                profileStrip
                Divider().background(HerdrColors.border)
            }

            if let tag = controller.latestReleaseTag, let url = controller.latestReleaseURL {
                Link(destination: url) {
                    HStack {
                        Text("发现新版本 \(tag) · 点击前往 Releases 查看")
                            .font(.caption.weight(.medium))
                            .foregroundColor(HerdrColors.green)
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .foregroundColor(HerdrColors.green)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(HerdrColors.green.opacity(0.14))
                }
                Divider().background(HerdrColors.border)
            }

            if !controller.discovery.hosts.isEmpty {
                hostStrip
                Divider().background(HerdrColors.border)
            }

            contentBody
        }
        .background(HerdrColors.background.ignoresSafeArea())
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Herdr 工作区")
                    .font(.headline.bold())
                    .foregroundColor(HerdrColors.textPrimary)
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusText)
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button {
                controller.refreshSnapshotNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(8)
            }
            Button {
                controller.openPairing()
            } label: {
                Image(systemName: "gearshape")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(HerdrColors.surface)
    }

    private var profileStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(controller.profiles) { profile in
                    let selected = profile.id == controller.activeProfileId
                    Button {
                        controller.switchProfile(to: profile.id)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: profile.usesDynamicDiscovery ? "network" : "globe")
                                .font(.caption2)
                            Text(profile.usesDynamicDiscovery ? "\(profile.displayProfileName) · 动态" : profile.displayProfileName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .foregroundColor(selected ? HerdrColors.green : HerdrColors.textPrimary)
                        .background(selected ? HerdrColors.green.opacity(0.18) : HerdrColors.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(selected ? HerdrColors.green : HerdrColors.border, lineWidth: 1)
                        )
                        .cornerRadius(8)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(HerdrColors.surface)
    }

    private var hostStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(controller.discovery.hosts) { host in
                    let selected = host.hostId == controller.selectedHostId
                    Button {
                        if host.isHerdrTunnel { controller.selectHost(host) }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "desktopcomputer")
                                .font(.caption)
                            Text(host.isHerdrTunnel ? host.name : "\(host.name) (非 Herdr)")
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .foregroundColor(selected ? HerdrColors.accent : (host.isHerdrTunnel ? HerdrColors.textPrimary : HerdrColors.textSecondary))
                        .background(selected ? HerdrColors.accent.opacity(0.2) : HerdrColors.surfaceElevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(selected ? HerdrColors.accent : HerdrColors.border, lineWidth: 1)
                        )
                        .cornerRadius(8)
                    }
                    .disabled(!host.isHerdrTunnel)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(HerdrColors.surface.opacity(0.75))
    }

    @ViewBuilder
    private var contentBody: some View {
        if controller.discovery.connectionState == .error {
            emptyState(title: "无法连接 Relay", subtitle: controller.discovery.error ?? "请检查网络或配对设置")
        } else if controller.discovery.hosts.isEmpty && controller.discovery.connectionState == .connected {
            emptyState(title: "暂无在线电脑", subtitle: "请确认 Mac 版 TermBridge Herdr.app 已开启「共享本机 Herdr」并连接到同一房间。")
        } else if controller.herdrHosts.isEmpty && !controller.discovery.hosts.isEmpty {
            emptyState(title: "未发现 Herdr 隧道主机", subtitle: "当前在线的主机不是 TermBridge Herdr 隧道端。")
        } else if controller.snapshotLoading && controller.snapshot == nil {
            VStack(spacing: 12) {
                Spacer()
                ProgressView().tint(HerdrColors.accent)
                Text("正在读取 \(controller.selectedHost?.name ?? "远端主机") 的 Herdr 状态...")
                    .font(.footnote)
                    .foregroundColor(HerdrColors.textSecondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if let err = controller.snapshotError, controller.snapshot == nil {
            emptyState(title: "读取 Herdr 失败", subtitle: err)
        } else if let snap = controller.snapshot, snap.workspaces.isEmpty {
            emptyState(title: "Herdr 中暂无打开的 Pane", subtitle: "在 Mac 上打开 Herdr 工作区后点击右上角刷新。")
        } else if let snap = controller.snapshot {
            ScrollView {
                LazyVStack(spacing: 14) {
                    if let err = controller.snapshotError {
                        Text("上次刷新失败: \(err)")
                            .font(.caption)
                            .foregroundColor(HerdrColors.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(HerdrColors.red.opacity(0.14))
                            .cornerRadius(10)
                    }
                    ForEach(snap.workspaces) { ws in
                        workspaceCard(ws)
                    }
                }
                .padding(14)
            }
            .refreshable {
                controller.refreshSnapshotNow()
            }
        } else {
            Spacer()
        }
    }

    private func workspaceCard(_ ws: HerdrWorkspace) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(ws.label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(HerdrColors.textPrimary)
                    .lineLimit(1)
                Spacer()
                Text("\(ws.panes.count) 个窗口")
                    .font(.caption2)
                    .foregroundColor(HerdrColors.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(HerdrColors.surfaceElevated.opacity(0.7))

            ForEach(Array(ws.panes.enumerated()), id: \.element.id) { idx, pane in
                if idx > 0 {
                    Divider().background(HerdrColors.border.opacity(0.6))
                }
                paneRow(pane)
            }
        }
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private func paneRow(_ pane: HerdrPane) -> some View {
        let (statusLabel, statusColor) = HerdrColors.formatPaneStatus(pane.status)
        return Button {
            controller.openPane(pane)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(HerdrColors.surfaceElevated)
                        .frame(width: 36, height: 36)
                    Image(systemName: "terminal")
                        .font(.subheadline)
                        .foregroundColor(statusColor)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(pane.displayTitle)
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(HerdrColors.textPrimary)
                            .lineLimit(1)
                        if let agent = pane.agent, !agent.isEmpty {
                            Text(agent)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(HerdrColors.purple)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(HerdrColors.purple.opacity(0.16))
                                .cornerRadius(6)
                        }
                    }

                    if let sub = pane.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundColor(HerdrColors.textSecondary.opacity(0.88))
                            .lineLimit(1)
                    }

                    HStack(spacing: 8) {
                        Text(pane.paneId)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(HerdrColors.textSecondary)
                        if let cwd = pane.shortCwd {
                            Text(cwd)
                                .font(.caption2)
                                .foregroundColor(HerdrColors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 4)

                Text(statusLabel)
                    .font(.caption2.weight(.medium))
                    .foregroundColor(statusColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(statusColor.opacity(0.15))
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func emptyState(title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(title)
                .font(.headline)
                .foregroundColor(HerdrColors.textPrimary)
            Text(subtitle)
                .font(.footnote)
                .foregroundColor(HerdrColors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
