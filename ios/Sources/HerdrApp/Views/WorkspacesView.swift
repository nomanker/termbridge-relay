import SwiftUI

struct WorkspacesView: View {
    @ObservedObject var controller: AppController

    @State private var showCreateWorkspace = false
    @State private var newWorkspaceLabel = ""
    @State private var newWorkspaceCwd = ""

    @State private var renameWorkspaceTarget: HerdrWorkspace? = nil
    @State private var renameWorkspaceText = ""

    @State private var createTabTarget: HerdrWorkspace? = nil
    @State private var newTabLabel = ""
    @State private var newTabCwd = ""

    @State private var renameTabTarget: HerdrPane? = nil
    @State private var renameTabText = ""

    @State private var closeWorkspaceTarget: HerdrWorkspace? = nil
    @State private var closeTabTarget: HerdrPane? = nil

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
        .alert("新建 Herdr 工作区", isPresented: $showCreateWorkspace) {
            TextField("工作区名称（可选）", text: $newWorkspaceLabel)
            TextField("工作目录（可选，如 ~/workspace）", text: $newWorkspaceCwd)
            Button("取消", role: .cancel) {}
            Button("创建并打开") {
                controller.createWorkspace(label: newWorkspaceLabel, cwd: newWorkspaceCwd)
            }
        }
        .alert("重命名工作区", isPresented: Binding(
            get: { renameWorkspaceTarget != nil },
            set: { if !$0 { renameWorkspaceTarget = nil } }
        )) {
            TextField("工作区名称", text: $renameWorkspaceText)
            Button("取消", role: .cancel) { renameWorkspaceTarget = nil }
            Button("保存") {
                if let ws = renameWorkspaceTarget {
                    controller.renameWorkspace(workspaceId: ws.workspaceId, newLabel: renameWorkspaceText)
                }
                renameWorkspaceTarget = nil
            }
        }
        .alert("在「\(createTabTarget?.label ?? "")」新建 Tab", isPresented: Binding(
            get: { createTabTarget != nil },
            set: { if !$0 { createTabTarget = nil } }
        )) {
            TextField("Tab 名称（可选）", text: $newTabLabel)
            TextField("工作目录（可选）", text: $newTabCwd)
            Button("取消", role: .cancel) { createTabTarget = nil }
            Button("新建并进入") {
                if let ws = createTabTarget {
                    controller.createTab(workspaceId: ws.workspaceId, label: newTabLabel, cwd: newTabCwd)
                }
                createTabTarget = nil
            }
        }
        .alert("重命名 Tab", isPresented: Binding(
            get: { renameTabTarget != nil },
            set: { if !$0 { renameTabTarget = nil } }
        )) {
            TextField("Tab 名称", text: $renameTabText)
            Button("取消", role: .cancel) { renameTabTarget = nil }
            Button("保存") {
                if let pane = renameTabTarget {
                    controller.renameTab(pane: pane, newLabel: renameTabText)
                }
                renameTabTarget = nil
            }
        }
        .alert("关闭工作区？", isPresented: Binding(
            get: { closeWorkspaceTarget != nil },
            set: { if !$0 { closeWorkspaceTarget = nil } }
        )) {
            Button("取消", role: .cancel) { closeWorkspaceTarget = nil }
            Button("关闭工作区", role: .destructive) {
                if let ws = closeWorkspaceTarget {
                    controller.closeWorkspace(workspaceId: ws.workspaceId)
                }
                closeWorkspaceTarget = nil
            }
        } message: {
            if let ws = closeWorkspaceTarget {
                Text("确定关闭工作区「\(ws.label)」及其中的 \(ws.panes.count) 个 Tab 吗？")
            }
        }
        .alert("关闭 Tab？", isPresented: Binding(
            get: { closeTabTarget != nil },
            set: { if !$0 { closeTabTarget = nil } }
        )) {
            Button("取消", role: .cancel) { closeTabTarget = nil }
            Button("关闭", role: .destructive) {
                if let pane = closeTabTarget {
                    controller.closeTab(pane: pane)
                }
                closeTabTarget = nil
            }
        } message: {
            if let pane = closeTabTarget {
                Text("确定关闭「\(pane.displayTitle)」（\(pane.paneId)）吗？该终端内正在运行的进程会被终止。")
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 2) {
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
            if controller.selectedHost != nil {
                Button {
                    controller.openDesktop()
                } label: {
                    Image(systemName: "desktopcomputer")
                        .foregroundColor(HerdrColors.green)
                        .padding(7)
                }
                .accessibilityLabel("远程桌面")

                Button {
                    controller.openDevBrowser()
                } label: {
                    Image(systemName: "globe")
                        .foregroundColor(HerdrColors.accent)
                        .padding(7)
                }
                .accessibilityLabel("电脑开发预览")

                Button {
                    newWorkspaceLabel = ""
                    newWorkspaceCwd = ""
                    showCreateWorkspace = true
                } label: {
                    Image(systemName: "plus")
                        .foregroundColor(HerdrColors.accent)
                        .padding(7)
                }
                .accessibilityLabel("新建工作区")
            }
            Button {
                controller.refreshSnapshotNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(7)
            }
            Button {
                controller.openPairing()
            } label: {
                Image(systemName: "gearshape")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(7)
            }
        }
        .padding(.horizontal, 12)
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
            .id("\(controller.activeProfileId)::\(controller.selectedHostId ?? "")")
            .refreshable {
                controller.refreshSnapshotNow()
            }
        } else {
            Spacer()
        }
    }

    private func workspaceCard(_ ws: HerdrWorkspace) -> some View {
        VStack(spacing: 0) {
            SwipeLeftActionRow(
                actionLabel: "删除工作区",
                onTrigger: { closeWorkspaceTarget = ws }
            ) {
                HStack(spacing: 8) {
                    Text(ws.label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(HerdrColors.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        renameWorkspaceText = ws.label
                        renameWorkspaceTarget = ws
                    } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundColor(HerdrColors.textSecondary)
                            .padding(5)
                    }
                    Button {
                        newTabLabel = ""
                        newTabCwd = ws.panes.first(where: { !($0.cwd ?? "").isEmpty })?.cwd ?? ""
                        createTabTarget = ws
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.caption2.weight(.semibold))
                            Text("Tab")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundColor(HerdrColors.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(HerdrColors.accent.opacity(0.16))
                        .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(HerdrColors.surfaceElevated)
            }

            ForEach(Array(ws.panes.enumerated()), id: \.element.id) { idx, pane in
                if idx > 0 {
                    Divider().background(HerdrColors.border.opacity(0.6))
                }
                SwipeLeftActionRow(
                    actionLabel: "关闭 Tab",
                    onTrigger: { closeTabTarget = pane }
                ) {
                    paneRow(pane)
                }
            }
        }
        .background(HerdrColors.surface)
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
        .cornerRadius(14)
    }

    private func paneRow(_ pane: HerdrPane) -> some View {
        let (statusLabel, statusColor) = HerdrColors.formatPaneStatus(pane.status)
        let isHighlighted = (controller.lastOpenedPaneId == pane.paneId)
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

                Button {
                    renameTabText = pane.displayTitle
                    renameTabTarget = pane
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                        .padding(6)
                }
                .buttonStyle(.plain)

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
            .background(
                ZStack {
                    HerdrColors.surface
                    if isHighlighted {
                        HerdrColors.accent.opacity(0.10)
                    }
                }
            )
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

/// Swipe-left action wrapper that snaps back cleanly and invokes `onTrigger` for confirmation,
/// rendering the red delete backdrop only while actively swiping left so there is zero red bleed.
private struct SwipeLeftActionRow<Content: View>: View {
    let actionLabel: String
    let onTrigger: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var offsetX: CGFloat = 0

    var body: some View {
        ZStack(alignment: .trailing) {
            if offsetX < -4 {
                HStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.semibold))
                    Text(actionLabel)
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.white)
                .padding(.trailing, 18)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(HerdrColors.red.opacity(0.85))
            }

            content()
                .offset(x: offsetX)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 20, coordinateSpace: .local)
                        .onChanged { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            guard abs(dx) > abs(dy) * 1.4, dx < 0 else { return }
                            offsetX = max(-110, dx)
                        }
                        .onEnded { value in
                            let triggered = offsetX < -68 || value.predictedEndTranslation.width < -110
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                offsetX = 0
                            }
                            if triggered {
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                                onTrigger()
                            }
                        }
                )
        }
        .clipped()
    }
}
