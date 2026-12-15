import Combine
import SwiftUI
import UIKit

private struct RadialEnvSlot: Identifiable, Equatable {
    let key: String
    let profile: PairingConfig
    let hostId: String?
    let hostName: String?
    let showHostSublabel: Bool
    let snapshot: CachedHostSnapshot?

    var id: String { key }
}

private enum RadialRingBand {
    case env
    case workspace
    case tab
}

struct RadialQuickSwitcherOverlay: View {
    @ObservedObject var controller: AppController

    @State private var expanded = false
    @State private var selectedEnvKey: String = ""
    @State private var selectedWorkspaceId: String = ""
    @State private var envScroll: Double = 0
    @State private var wsScroll: Double = 0
    @State private var tabScroll: Double = 0
    @State private var keyboardVisible = false

    @State private var dragBand: RadialRingBand? = nil
    @State private var lastDragAngle: Double? = nil
    @State private var lastHapticIndex: Int = -1

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let anchorX = w
            let anchorY = min(max(h * 0.56, 248), max(248, h - 236))

            ZStack {
                if expanded {
                    expandedWheel(width: w, height: h, anchorX: anchorX, anchorY: anchorY)
                        .transition(.opacity)
                } else if !keyboardVisible {
                    collapsedOrb(width: w, height: h)
                }
            }
            .animation(.easeOut(duration: 0.19), value: expanded)
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
            if expanded { expanded = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
    }

    private func collapsedOrb(width: CGFloat, height: CGFloat) -> some View {
        let orbSize: CGFloat = 46
        let orbY = min(max(height * 0.56, height * 0.16), height * 0.84)
        let orbX = width - orbSize / 2 + 4

        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            openWheel()
        } label: {
            ZStack {
                Circle()
                    .fill(HerdrColors.surfaceElevated.opacity(0.95))
                    .frame(width: orbSize, height: orbSize)
                    .overlay(Circle().stroke(HerdrColors.border, lineWidth: 1.2))
                    .shadow(color: .black.opacity(0.45), radius: 8, x: -2, y: 3)

                Canvas { ctx, size in
                    let center = CGPoint(x: size.width * 0.62, y: size.height * 0.5)
                    var outer = Path()
                    outer.addArc(center: center, radius: 15, startAngle: .degrees(125), endAngle: .degrees(235), clockwise: false)
                    ctx.stroke(outer, with: .color(HerdrColors.green), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                    var mid = Path()
                    mid.addArc(center: center, radius: 10, startAngle: .degrees(125), endAngle: .degrees(235), clockwise: false)
                    ctx.stroke(mid, with: .color(HerdrColors.purple), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                    let dot = CGRect(x: center.x - 3.2, y: center.y - 3.2, width: 6.4, height: 6.4)
                    ctx.fill(Path(ellipseIn: dot), with: .color(HerdrColors.accent))
                }
                .frame(width: orbSize, height: orbSize)
            }
        }
        .buttonStyle(.plain)
        .position(x: orbX, y: orbY)
        .accessibilityLabel("快捷切会话轮盘")
    }

    private func expandedWheel(width: CGFloat, height: CGFloat, anchorX: CGFloat, anchorY: CGFloat) -> some View {
        let topSafe: CGFloat = 68
        let bottomSafe: CGFloat = 56
        let maxR = max(220, min(width - 54, min(anchorY - topSafe, height - bottomSafe - anchorY) / 0.94))
        let rEnv = maxR * 0.33
        let rWs = maxR * 0.63
        let rTab = maxR * 0.94

        let slots = buildEnvSlots()
        let selectedSlot = slots.first(where: { $0.key == selectedEnvKey }) ?? slots.first
        let workspaces = selectedSlot?.snapshot?.workspaces ?? []
        let selectedWs = workspaces.first(where: { $0.workspaceId == selectedWorkspaceId }) ?? workspaces.first
        let panes = selectedWs?.panes ?? []

        let envWindow = visibleWindow(items: slots, scroll: envScroll, maxVisible: 4)
        let wsWindow = visibleWindow(items: workspaces, scroll: wsScroll, maxVisible: 5)
        let tabWindow = visibleWindow(items: panes, scroll: tabScroll, maxVisible: 7)

        let selectedEnvPos: CGPoint? = {
            guard let sel = selectedSlot,
                  let idx = envWindow.firstIndex(where: { $0.item.key == sel.key }) else { return nil }
            return polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rEnv, angleDeg: envWindow[idx].angleDeg)
        }()

        let selectedWsPos: CGPoint? = {
            guard let sel = selectedWs,
                  let idx = wsWindow.firstIndex(where: { $0.item.workspaceId == sel.workspaceId }) else { return nil }
            return polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rWs, angleDeg: wsWindow[idx].angleDeg)
        }()

        return ZStack {
            // Dimmed scrim with circular band drag scrolling
            Color(red: 0.02, green: 0.031, blue: 0.051).opacity(0.76)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    expanded = false
                }
                .gesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            handleRingDrag(
                                location: value.location,
                                anchorX: anchorX,
                                anchorY: anchorY,
                                maxR: maxR,
                                envCount: slots.count,
                                wsCount: workspaces.count,
                                tabCount: panes.count
                            )
                        }
                        .onEnded { _ in
                            dragBand = nil
                            lastDragAngle = nil
                            lastHapticIndex = -1
                        }
                )

            // Dashed guide arcs & connecting radial lines
            Canvas { ctx, _ in
                let center = CGPoint(x: anchorX, y: anchorY)
                for (r, color) in [(rEnv, HerdrColors.accent), (rWs, HerdrColors.purple), (rTab, HerdrColors.green)] {
                    var arc = Path()
                    arc.addArc(center: center, radius: r, startAngle: .degrees(102), endAngle: .degrees(258), clockwise: false)
                    ctx.stroke(
                        arc,
                        with: .color(color.opacity(0.28)),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 5])
                    )
                }

                if let envPt = selectedEnvPos {
                    var line = Path()
                    line.move(to: center)
                    line.addLine(to: envPt)
                    ctx.stroke(line, with: .color(HerdrColors.accent.opacity(0.5)), lineWidth: 1.5)
                    if let wsPt = selectedWsPos {
                        var line2 = Path()
                        line2.move(to: envPt)
                        line2.addLine(to: wsPt)
                        ctx.stroke(line2, with: .color(HerdrColors.purple.opacity(0.5)), lineWidth: 1.5)
                    }
                }
            }
            .allowsHitTesting(false)

            // Ring 1: Environment / Host nodes
            ForEach(envWindow, id: \.item.id) { entry in
                let pt = polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rEnv, angleDeg: entry.angleDeg)
                let isSelected = entry.item.key == selectedSlot?.key
                let title = entry.item.profile.displayProfileName
                let subtitle = entry.item.showHostSublabel ? entry.item.hostName : nil

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedEnvKey = entry.item.key
                    selectedWorkspaceId = entry.item.snapshot?.workspaces.first?.workspaceId ?? ""
                    wsScroll = 0
                    tabScroll = 0
                    controller.refreshProfilePreview(profileId: entry.item.profile.id, force: false)
                } label: {
                    ringChip(
                        title: title,
                        subtitle: subtitle,
                        accent: HerdrColors.accent,
                        selected: isSelected,
                        maxWidth: 96
                    )
                }
                .buttonStyle(.plain)
                .position(pt)
            }

            // Ring 2: Workspace nodes (or sync/switch placeholder)
            if workspaces.isEmpty, let slot = selectedSlot {
                let pt = polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rWs, angleDeg: 0)
                let syncing = controller.previewingProfileIds.contains(slot.profile.id)
                Button {
                    if syncing {
                        controller.refreshProfilePreview(profileId: slot.profile.id, force: true)
                    } else {
                        expanded = false
                        controller.switchProfile(to: slot.profile.id)
                    }
                } label: {
                    ringChip(
                        title: syncing ? "同步中..." : "点此切换环境",
                        subtitle: nil,
                        accent: HerdrColors.purple,
                        selected: false,
                        maxWidth: 118
                    )
                }
                .buttonStyle(.plain)
                .position(pt)
            } else {
                ForEach(wsWindow, id: \.item.id) { entry in
                    let pt = polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rWs, angleDeg: entry.angleDeg)
                    let isSelected = entry.item.workspaceId == selectedWs?.workspaceId

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        selectedWorkspaceId = entry.item.workspaceId
                        tabScroll = 0
                    } label: {
                        ringChip(
                            title: entry.item.label,
                            subtitle: "\(entry.item.panes.count) Tab",
                            accent: HerdrColors.purple,
                            selected: isSelected,
                            maxWidth: 112
                        )
                    }
                    .buttonStyle(.plain)
                    .position(pt)
                }
            }

            // Ring 3: Tab / Pane nodes
            ForEach(tabWindow, id: \.item.id) { entry in
                let pt = polarPoint(anchorX: anchorX, anchorY: anchorY, radius: rTab, angleDeg: entry.angleDeg)
                let isCurrent = controller.paneViewer?.pane.paneId == entry.item.paneId
                    && controller.paneViewer?.host.hostId == selectedSlot?.hostId

                Button {
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                    expanded = false
                    if let slot = selectedSlot, let hostId = slot.hostId {
                        controller.jumpToTab(
                            profileId: slot.profile.id,
                            hostId: hostId,
                            hostName: slot.hostName ?? hostId,
                            pane: entry.item.toHerdrPane()
                        )
                    }
                } label: {
                    ringChip(
                        title: entry.item.displayTitle,
                        subtitle: entry.item.agent,
                        accent: HerdrColors.green,
                        selected: isCurrent,
                        maxWidth: 122
                    )
                }
                .buttonStyle(.plain)
                .position(pt)
            }

            // Right-edge close hub button
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                expanded = false
            } label: {
                ZStack {
                    Circle()
                        .fill(HerdrColors.surfaceElevated)
                        .frame(width: 44, height: 44)
                        .overlay(Circle().stroke(HerdrColors.border, lineWidth: 1.2))
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(HerdrColors.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .position(x: anchorX - 20, y: anchorY)

            // Bottom legend
            VStack {
                Spacer()
                HStack(spacing: 14) {
                    legendDot(color: HerdrColors.accent, label: "内环: 环境")
                    legendDot(color: HerdrColors.purple, label: "中环: Workspace")
                    legendDot(color: HerdrColors.green, label: "外环: Tab 直达")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(HerdrColors.surface.opacity(0.92))
                .overlay(Capsule().stroke(HerdrColors.border, lineWidth: 1))
                .clipShape(Capsule())
                .padding(.bottom, 22)
            }
            .allowsHitTesting(false)
        }
    }

    private func ringChip(title: String, subtitle: String?, accent: Color, selected: Bool, maxWidth: CGFloat) -> some View {
        VStack(spacing: 1) {
            Text(title)
                .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                .foregroundColor(selected ? HerdrColors.textPrimary : HerdrColors.textPrimary.opacity(0.92))
                .lineLimit(1)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(selected ? accent : HerdrColors.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: maxWidth)
        .background(selected ? accent.opacity(0.28) : HerdrColors.surface.opacity(0.95))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? accent : HerdrColors.border, lineWidth: selected ? 1.5 : 1)
        )
        .cornerRadius(10)
        .shadow(color: .black.opacity(0.35), radius: 5, x: 0, y: 2)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.caption2)
                .foregroundColor(HerdrColors.textSecondary)
        }
    }

    // MARK: - Helpers & Geometry

    private func openWheel() {
        let slots = buildEnvSlots()
        let activeKey = "\(controller.activeProfileId)::\(controller.selectedHostId ?? "none")"
        let initialSlot = slots.first(where: { $0.key == activeKey })
            ?? slots.first(where: { $0.profile.id == controller.activeProfileId })
            ?? slots.first
        selectedEnvKey = initialSlot?.key ?? ""
        let currentWsId = controller.paneViewer?.pane.workspaceId
        if let wsId = currentWsId,
           initialSlot?.snapshot?.workspaces.contains(where: { $0.workspaceId == wsId }) == true {
            selectedWorkspaceId = wsId
        } else {
            selectedWorkspaceId = initialSlot?.snapshot?.workspaces.first?.workspaceId ?? ""
        }
        envScroll = 0
        wsScroll = 0
        tabScroll = 0
        expanded = true

        // Non-disruptive background preview for up to 3 other valid profiles
        let others = controller.profiles.filter { $0.id != controller.activeProfileId && $0.isValid }.prefix(3)
        for p in others {
            controller.refreshProfilePreview(profileId: p.id, force: false)
        }
    }

    private func buildEnvSlots() -> [RadialEnvSlot] {
        var result: [RadialEnvSlot] = []
        let validProfiles = controller.profiles.filter(\.isValid)

        for profile in validProfiles {
            let isActive = (profile.id == controller.activeProfileId)
            var hosts: [(hostId: String, hostName: String)] = []

            if isActive && controller.discovery.connectionState == .connected {
                hosts = controller.herdrHosts.map { ($0.hostId, $0.name) }
            } else {
                var seen = Set<String>()
                if isActive {
                    for h in controller.herdrHosts {
                        if seen.insert(h.hostId).inserted {
                            hosts.append((h.hostId, h.name))
                        }
                    }
                    if let sel = controller.selectedHostId, !sel.isEmpty, seen.insert(sel).inserted {
                        hosts.append((sel, controller.selectedHost?.name ?? sel))
                    }
                }
                let cachedForProfile = controller.cachedHostSnapshots.values
                    .filter { $0.profileId == profile.id }
                    .sorted { $0.updatedAtMs > $1.updatedAtMs }
                for c in cachedForProfile {
                    if seen.insert(c.hostId).inserted {
                        hosts.append((c.hostId, c.hostName))
                    }
                }
            }

            if hosts.isEmpty {
                result.append(RadialEnvSlot(
                    key: "\(profile.id)::none",
                    profile: profile,
                    hostId: nil,
                    hostName: nil,
                    showHostSublabel: false,
                    snapshot: nil
                ))
            } else {
                let showSub = hosts.count > 1
                for h in hosts {
                    let key = "\(profile.id)::\(h.hostId)"
                    var snap = controller.cachedHostSnapshots[key]
                    if isActive && h.hostId == controller.selectedHostId, let live = controller.snapshot {
                        snap = CachedHostSnapshot(
                            profileId: profile.id,
                            hostId: h.hostId,
                            hostName: h.hostName,
                            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                            workspaces: live.workspaces.map { ws in
                                CachedWorkspaceSummary(
                                    workspaceId: ws.workspaceId,
                                    label: ws.label,
                                    panes: ws.panes.map { p in
                                        CachedPaneSummary(
                                            paneId: p.paneId,
                                            tabId: p.tabId,
                                            workspaceId: p.workspaceId,
                                            workspaceLabel: p.workspaceLabel,
                                            title: p.displayTitle,
                                            agent: p.agent,
                                            status: p.status
                                        )
                                    }
                                )
                            }
                        )
                    }
                    result.append(RadialEnvSlot(
                        key: key,
                        profile: profile,
                        hostId: h.hostId,
                        hostName: h.hostName,
                        showHostSublabel: showSub,
                        snapshot: snap
                    ))
                }
            }
        }
        return result
    }

    private func visibleWindow<T>(items: [T], scroll: Double, maxVisible: Int) -> [(item: T, angleDeg: Double)] {
        guard !items.isEmpty else { return [] }
        let count = min(items.count, maxVisible)
        let maxStart = max(0, items.count - count)
        let start = min(maxStart, max(0, Int(scroll.rounded())))
        let slice = Array(items[start..<(start + count)])

        let spanDeg: Double
        switch count {
        case 1: spanDeg = 0
        case 2: spanDeg = 44
        case 3: spanDeg = 78
        case 4: spanDeg = 104
        case 5: spanDeg = 122
        default: spanDeg = 136
        }

        if count == 1 {
            return [(slice[0], 0)]
        }
        let step = spanDeg / Double(count - 1)
        let startAngle = -spanDeg / 2.0
        return slice.enumerated().map { idx, item in
            (item, startAngle + Double(idx) * step)
        }
    }

    private func polarPoint(anchorX: CGFloat, anchorY: CGFloat, radius: CGFloat, angleDeg: Double) -> CGPoint {
        let rad = angleDeg * .pi / 180.0
        return CGPoint(
            x: anchorX - CGFloat(cos(rad)) * radius,
            y: anchorY + CGFloat(sin(rad)) * radius
        )
    }

    private func handleRingDrag(
        location: CGPoint,
        anchorX: CGFloat,
        anchorY: CGFloat,
        maxR: CGFloat,
        envCount: Int,
        wsCount: Int,
        tabCount: Int
    ) {
        let dx = anchorX - location.x
        let dy = location.y - anchorY
        let dist = hypot(dx, dy)
        let angle = atan2(Double(dy), Double(max(1, dx)))

        if dragBand == nil {
            if dist < maxR * 0.48 {
                dragBand = .env
            } else if dist < maxR * 0.78 {
                dragBand = .workspace
            } else if dist <= maxR * 1.18 {
                dragBand = .tab
            } else {
                return
            }
            lastDragAngle = angle
            return
        }

        guard let band = dragBand, let prev = lastDragAngle else { return }
        let delta = (angle - prev) * 2.8
        lastDragAngle = angle

        switch band {
        case .env:
            let limit = Double(max(0, envCount - 4))
            envScroll = min(limit, max(0, envScroll - delta))
            fireDetent(Int(envScroll.rounded()))
        case .workspace:
            let limit = Double(max(0, wsCount - 5))
            wsScroll = min(limit, max(0, wsScroll - delta))
            fireDetent(Int(wsScroll.rounded()))
        case .tab:
            let limit = Double(max(0, tabCount - 7))
            tabScroll = min(limit, max(0, tabScroll - delta))
            fireDetent(Int(tabScroll.rounded()))
        }
    }

    private func fireDetent(_ idx: Int) {
        if idx != lastHapticIndex {
            lastHapticIndex = idx
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }
}
