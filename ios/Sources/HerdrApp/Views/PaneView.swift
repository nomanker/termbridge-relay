import PhotosUI
import SwiftUI
import UIKit

private struct QuickKeyItem: Identifiable {
    let label: String
    let key: String
    let danger: Bool
    var id: String { key }
}

private let QUICK_KEYS: [QuickKeyItem] = [
    QuickKeyItem(label: "Enter", key: "enter", danger: false),
    QuickKeyItem(label: "Esc", key: "esc", danger: false),
    QuickKeyItem(label: "Ctrl+C", key: "ctrl+c", danger: true),
    QuickKeyItem(label: "Tab", key: "tab", danger: false),
    QuickKeyItem(label: "S-Tab", key: "shift+tab", danger: false),
    QuickKeyItem(label: "↑", key: "up", danger: false),
    QuickKeyItem(label: "↓", key: "down", danger: false),
    QuickKeyItem(label: "PgUp", key: "pageup", danger: false),
    QuickKeyItem(label: "PgDn", key: "pagedown", danger: false),
    QuickKeyItem(label: "←", key: "left", danger: false),
    QuickKeyItem(label: "→", key: "right", danger: false),
    QuickKeyItem(label: "⌫", key: "backspace", danger: false),
    QuickKeyItem(label: "Ctrl+D", key: "ctrl+d", danger: false),
    QuickKeyItem(label: "Ctrl+L", key: "ctrl+l", danger: false),
]

struct PaneView: View {
    @ObservedObject var controller: AppController

    @State private var inputText = ""
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFilesSheet = false
    @State private var showRenameAlert = false
    @State private var renameText = ""
    @State private var hasInitialScrolled = false
    @State private var toastHint: String? = nil

    private var viewer: PaneViewerState? { controller.paneViewer }

    var body: some View {
        if let viewer {
            VStack(spacing: 0) {
                topBar(viewer)
                subToolbar(viewer)
                Divider().background(HerdrColors.border)

                if let err = viewer.error {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(HerdrColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(HerdrColors.red.opacity(0.14))
                }

                if let toastHint {
                    Text(toastHint)
                        .font(.caption)
                        .foregroundColor(HerdrColors.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(HerdrColors.accent.opacity(0.12))
                }

                if viewer.chatMode {
                    AgentChatView(
                        viewer: viewer,
                        onSwitchToTerminal: { controller.toggleChatMode() },
                        onLoadMore: { controller.loadMoreChatMessages() },
                        onClickFile: { remotePath in
                            showFilesSheet = true
                            controller.downloadRemoteFile(remotePath)
                        },
                        onClickUrl: { url in
                            controller.openUrl(url)
                        }
                    )
                } else {
                    terminalViewport(viewer)
                }

                Divider().background(HerdrColors.border)
                if !viewer.chatMode {
                    quickKeyBar
                }
                if !viewer.attachments.isEmpty {
                    attachmentStrip(viewer)
                }
                composerBar(viewer)
            }
            .background(HerdrColors.background.ignoresSafeArea())
            .sheet(isPresented: $showFilesSheet) {
                RemoteFilesSheet(controller: controller)
            }
            .alert("重命名 Tab", isPresented: $showRenameAlert) {
                TextField("Tab 名称", text: $renameText)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    controller.renameTab(pane: viewer.pane, newLabel: renameText)
                }
            }
            .onChange(of: selectedPhotoItems) { _, items in
                guard !items.isEmpty else { return }
                let picked = items
                selectedPhotoItems = []
                Task {
                    for item in picked {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let uiImage = UIImage(data: data) {
                            await MainActor.run {
                                controller.attachImage(uiImage, name: "photo.jpg")
                            }
                        }
                    }
                }
            }
        }
    }

    private func topBar(_ viewer: PaneViewerState) -> some View {
        let (statusText, statusColor) = HerdrColors.formatPaneStatus(viewer.pane.status)
        let badgeCount = mergedFileCount(viewer)
        return HStack(spacing: 4) {
            Button {
                controller.closePane()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(8)
            }

            Button {
                renameText = viewer.pane.displayTitle
                showRenameAlert = true
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(viewer.pane.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(HerdrColors.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "pencil")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.textSecondary.opacity(0.8))
                        Text(statusText)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(statusColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(statusColor.opacity(0.16))
                            .clipShape(Capsule())
                    }
                    Text("\(viewer.host.name) · \(viewer.pane.workspaceLabel) · \(viewer.pane.paneId)")
                        .font(.caption2)
                        .foregroundColor(HerdrColors.textSecondary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)

            Button {
                showFilesSheet = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "arrow.down.circle")
                        .foregroundColor(badgeCount == 0 ? HerdrColors.textSecondary : HerdrColors.accent)
                        .padding(6)
                    if badgeCount > 0 {
                        Text("\(min(badgeCount, 9))")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(HerdrColors.background)
                            .frame(width: 14, height: 14)
                            .background(HerdrColors.accent)
                            .clipShape(Circle())
                    }
                }
            }

            if !viewer.chatMode {
                Button {
                    controller.toggleCompactMobile()
                } label: {
                    Image(systemName: viewer.compactMobile ? "sparkles" : "terminal")
                        .foregroundColor(viewer.compactMobile ? HerdrColors.accent : HerdrColors.textSecondary)
                        .padding(6)
                }

                Button {
                    controller.togglePaneMode()
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundColor(viewer.mode == .history ? HerdrColors.accent : HerdrColors.textSecondary)
                        .padding(6)
                }
            }

            Button {
                controller.refreshPaneNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundColor(HerdrColors.textPrimary)
                    .padding(6)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(HerdrColors.surface)
    }

    private func subToolbar(_ viewer: PaneViewerState) -> some View {
        let modeText: String = {
            if viewer.chatMode {
                let prov = viewer.chatSnapshot?.provider.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let label = prov.isEmpty ? "对话" : prov.uppercased()
                if let snap = viewer.chatSnapshot {
                    if snap.state == "ready" {
                        return "\(label) · \(snap.messages.count)/\(snap.total)条"
                    } else if snap.state == "pending" {
                        return "\(label) · 新会话"
                    }
                }
                return "\(label) · 同步中"
            }
            var parts = [
                viewer.mode == .live ? "● 实时 (\(viewer.historyLines)行)" : "历史 (\(viewer.historyLines)行)",
                viewer.compactMobile ? "精简" : "原始 \(viewer.pane.cols)×\(viewer.pane.rows)",
            ]
            if viewer.compactMobile, let hint = viewer.mobileDocument.footerHint {
                parts.append(hint)
            }
            return parts.joined(separator: " · ")
        }()

        let idealMobileCols = min(62, max(44, Int(((UIScreen.main.bounds.width - 28) / (viewer.fontSize * 0.61)).rounded(.down))))
        let widthPillText: String = {
            if viewer.mobileWidthUpdating { return "调整中…" }
            if viewer.mobileWidthActive { return "手机宽 \(viewer.mobileWidthCols ?? idealMobileCols)列" }
            return "手机宽"
        }()

        return HStack(spacing: 8) {
            Text(modeText)
                .font(.caption2)
                .foregroundColor((viewer.chatMode || viewer.mode == .history) ? HerdrColors.accent : HerdrColors.textSecondary)
                .lineLimit(1)
            Spacer()

            Button {
                controller.toggleChatMode()
            } label: {
                Text(viewer.chatMode ? "对话 ✓" : "对话")
                    .font(.system(size: 10.5, weight: viewer.chatMode ? .semibold : .medium))
                    .foregroundColor(viewer.chatMode ? HerdrColors.accent : HerdrColors.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(viewer.chatMode ? HerdrColors.accent.opacity(0.18) : HerdrColors.surface)
                    .overlay(
                        Capsule().stroke(
                            viewer.chatMode ? HerdrColors.accent.opacity(0.65) : HerdrColors.border,
                            lineWidth: 1
                        )
                    )
                    .clipShape(Capsule())
            }

            if !viewer.chatMode {
                Button {
                    controller.toggleMobileWidth(targetCols: idealMobileCols)
                } label: {
                    Text(widthPillText)
                        .font(.system(size: 10.5, weight: viewer.mobileWidthActive ? .semibold : .medium))
                        .foregroundColor(viewer.mobileWidthActive ? HerdrColors.accent : HerdrColors.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(viewer.mobileWidthActive ? HerdrColors.accent.opacity(0.18) : HerdrColors.surface)
                        .overlay(
                            Capsule().stroke(
                                viewer.mobileWidthActive ? HerdrColors.accent.opacity(0.65) : HerdrColors.border,
                                lineWidth: 1
                            )
                        )
                        .clipShape(Capsule())
                }
                .disabled(viewer.mobileWidthUpdating)
            }

            Button("A-") { controller.adjustFontSize(-1) }
                .font(.caption.weight(.medium))
                .foregroundColor(HerdrColors.textSecondary)
            Button("A+") { controller.adjustFontSize(1) }
                .font(.caption.weight(.medium))
                .foregroundColor(HerdrColors.textSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(HerdrColors.surfaceElevated.opacity(0.6))
    }

    private func terminalViewport(_ viewer: PaneViewerState) -> some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                if viewer.loading && viewer.rawText.isEmpty {
                    VStack {
                        Spacer()
                        ProgressView().tint(HerdrColors.accent)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Spacer()
                                Button {
                                    controller.loadMoreHistory()
                                } label: {
                                    Text(viewer.historyLines < 3000
                                         ? "↑ 加载更多历史记录（当前 \(viewer.historyLines) 行）"
                                         : "已加载最近 \(viewer.historyLines) 行")
                                        .font(.caption2)
                                        .foregroundColor(HerdrColors.accent)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 5)
                                        .background(HerdrColors.surface)
                                        .overlay(Capsule().stroke(HerdrColors.border, lineWidth: 1))
                                        .clipShape(Capsule())
                                }
                                Spacer()
                            }

                            if viewer.compactMobile {
                                ForEach(viewer.mobileDocument.blocks) { block in
                                    switch block {
                                    case .divider:
                                        Divider()
                                            .background(HerdrColors.border.opacity(0.75))
                                            .padding(.vertical, 3)
                                    case .taskItem(_, let text):
                                        Text(text)
                                            .font(.system(size: max(10, viewer.fontSize - 0.5), design: .monospaced))
                                            .foregroundColor(HerdrColors.textPrimary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                            .background(HerdrColors.surface)
                                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border.opacity(0.7), lineWidth: 1))
                                            .cornerRadius(10)
                                    case .textGroup(_, let text):
                                        Text(text)
                                            .font(.system(size: viewer.fontSize, design: .monospaced))
                                            .foregroundColor(HerdrColors.textPrimary)
                                            .lineSpacing(viewer.fontSize * 0.38)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            } else {
                                Text(viewer.rawAttributed)
                                    .font(.system(size: viewer.fontSize, design: .monospaced))
                                    .foregroundColor(HerdrColors.textPrimary)
                                    .lineSpacing(viewer.fontSize * 0.30)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            Color.clear.frame(height: 1).id("BOTTOM_ANCHOR")
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        if let remotePath = FilePathDetector.extractRemotePath(fromLink: url) {
                            showFilesSheet = true
                            controller.downloadRemoteFile(remotePath)
                            return .handled
                        }
                        let abs = url.absoluteString
                        if DevUrlPolicy.isHttpUrl(abs) {
                            controller.openUrl(abs)
                            return .handled
                        }
                        return .systemAction
                    })
                    .onChange(of: viewer.revision) { _, _ in
                        if !hasInitialScrolled && !viewer.rawText.isEmpty {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                                hasInitialScrolled = true
                            }
                        }
                    }
                    .onChange(of: viewer.rawText.count) { _, newCount in
                        if !hasInitialScrolled && newCount > 0 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                                hasInitialScrolled = true
                            }
                        }
                    }
                    .onAppear {
                        if !viewer.rawText.isEmpty && !hasInitialScrolled {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                                proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                                hasInitialScrolled = true
                            }
                        }
                    }
                }

                Button {
                    withAnimation {
                        proxy.scrollTo("BOTTOM_ANCHOR", anchor: .bottom)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.accent)
                        Text("到底部")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.textPrimary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(HerdrColors.surfaceElevated.opacity(0.92))
                    .overlay(Capsule().stroke(HerdrColors.border, lineWidth: 1))
                    .clipShape(Capsule())
                }
                .padding(.trailing, 12)
                .padding(.bottom, 10)
            }
        }
    }

    private var quickKeyBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(QUICK_KEYS) { qk in
                    Button {
                        controller.sendKey(qk.key)
                    } label: {
                        Text(qk.label)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(qk.danger ? HerdrColors.red : HerdrColors.textPrimary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(qk.danger ? HerdrColors.red.opacity(0.18) : HerdrColors.surfaceElevated)
                            .cornerRadius(8)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
        }
        .background(HerdrColors.surface)
    }

    private func attachmentStrip(_ viewer: PaneViewerState) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(viewer.attachments) { att in
                    ZStack(alignment: .topTrailing) {
                        ZStack(alignment: .bottomTrailing) {
                            Group {
                                if let img = att.thumbnail {
                                    Image(uiImage: img)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    HerdrColors.surfaceElevated
                                }
                            }
                            .frame(width: 60, height: 60)
                            .clipped()
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(
                                        att.status == .ready ? HerdrColors.green
                                        : (att.status == .failed ? HerdrColors.red : HerdrColors.accent),
                                        lineWidth: 1.5
                                    )
                            )

                            switch att.status {
                            case .uploading:
                                ZStack {
                                    Color.black.opacity(0.45)
                                    ProgressView().tint(HerdrColors.accent).scaleEffect(0.75)
                                }
                                .frame(width: 60, height: 60)
                                .cornerRadius(10)
                            case .ready:
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(HerdrColors.green)
                                    .background(Circle().fill(HerdrColors.background))
                                    .padding(3)
                            case .failed:
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.caption)
                                    .foregroundColor(HerdrColors.red)
                                    .background(Circle().fill(HerdrColors.background))
                                    .padding(3)
                            }
                        }
                        .onTapGesture {
                            if att.status == .failed {
                                controller.retryAttachment(att.id)
                            }
                        }

                        Button {
                            controller.removeAttachment(att.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.7)))
                        }
                        .offset(x: 4, y: -4)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(HerdrColors.surface)
    }

    private func composerBar(_ viewer: PaneViewerState) -> some View {
        let uploading = viewer.attachments.contains { $0.status == .uploading }
        return HStack(alignment: .bottom, spacing: 6) {
            PhotosPicker(selection: $selectedPhotoItems, maxSelectionCount: 5, matching: .images) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title3)
                    .foregroundColor(HerdrColors.textSecondary)
                    .frame(width: 36, height: 38)
            }

            Button {
                pasteFromClipboard()
            } label: {
                Image(systemName: "doc.on.clipboard")
                    .font(.body)
                    .foregroundColor(HerdrColors.textSecondary)
                    .frame(width: 34, height: 38)
            }

            TextField(
                viewer.attachments.isEmpty ? "输入消息（支持语音 / 粘贴图片）..." : "输入附言（可直接发送图片）...",
                text: $inputText,
                axis: .vertical
            )
            .lineLimit(1...4)
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(HerdrColors.background)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(HerdrColors.border, lineWidth: 1))
            .cornerRadius(12)

            Button {
                let text = inputText
                inputText = ""
                controller.sendComposerMessage(text, pressEnter: true)
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill((viewer.sending || uploading) ? HerdrColors.surfaceElevated : HerdrColors.accent)
                        .frame(width: 44, height: 40)
                    if viewer.sending || uploading {
                        ProgressView().tint(HerdrColors.accent).scaleEffect(0.75)
                    } else {
                        Image(systemName: "paperplane.fill")
                            .foregroundColor(HerdrColors.background)
                    }
                }
            }
            .disabled(viewer.sending || uploading)
        }
        .padding(.horizontal, 8)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(HerdrColors.surface)
    }

    private func mergedFileCount(_ viewer: PaneViewerState) -> Int {
        let detectedSet = Set(viewer.detectedFiles.map(\.remotePath))
        let extra = viewer.downloads.keys.filter { !detectedSet.contains($0) }.count
        return viewer.detectedFiles.count + extra
    }

    private func pasteFromClipboard() {
        let pb = UIPasteboard.general
        if let image = pb.image {
            controller.attachImage(image, name: "clipboard.jpg")
            return
        }
        if let str = pb.string, !str.isEmpty {
            inputText += str
            return
        }
        showBriefToast("剪贴板里没有文字或图片")
    }

    private func showBriefToast(_ text: String) {
        toastHint = text
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toastHint == text { toastHint = nil }
        }
    }
}

private struct RemoteFilesSheet: View {
    @ObservedObject var controller: AppController
    @Environment(\.dismiss) private var dismiss
    @State private var customPath = ""

    private func mergedFiles(_ viewer: PaneViewerState) -> [DetectedFile] {
        let detectedSet = Set(viewer.detectedFiles.map(\.remotePath))
        let extras: [DetectedFile] = viewer.downloads.keys
            .filter { !detectedSet.contains($0) }
            .sorted()
            .map { path in
                let name = (path as NSString).lastPathComponent
                let dir = (path as NSString).deletingLastPathComponent
                return DetectedFile(remotePath: path, fileName: name.isEmpty ? path : name, shortDir: dir)
            }
        return extras + viewer.detectedFiles
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("自动识别当前窗口或对话中出现的 Mac 文件路径，下载后可通过系统分享保存到「文件」或直接预览（私密凭据文件受保护禁止下载）。")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)

                    HStack(spacing: 8) {
                        TextField("手动输入 Mac 路径（如 ~/Desktop/a.png）", text: $customPath)
                            .font(.system(.footnote, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(10)
                            .background(HerdrColors.background)
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
                            .cornerRadius(10)
                        Button("下载") {
                            let p = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !p.isEmpty { controller.downloadRemoteFile(p) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let viewer = controller.paneViewer {
                        let ck = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !ck.isEmpty, let st = viewer.downloads[ck] {
                            downloadStatusView(st)
                        }

                        let allFiles = mergedFiles(viewer)
                        if allFiles.isEmpty {
                            Text("当前窗口输出中暂未检测到文件路径，可在上方手动输入路径下载。")
                                .font(.footnote)
                                .foregroundColor(HerdrColors.textSecondary)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(allFiles) { file in
                                let st = viewer.downloads[file.remotePath]
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(file.fileName)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(HerdrColors.textPrimary)
                                                .lineLimit(1)
                                            Text(file.shortDir)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundColor(HerdrColors.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        switch st {
                                        case .downloading:
                                            ProgressView().tint(HerdrColors.accent)
                                        case .done(let url, _):
                                            ShareLink(item: url) {
                                                Label("打开/保存", systemImage: "square.and.arrow.up")
                                                    .font(.caption.weight(.medium))
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.small)
                                        case .failed:
                                            Button("重试") {
                                                controller.downloadRemoteFile(file.remotePath)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        case nil:
                                            Button("下载") {
                                                controller.downloadRemoteFile(file.remotePath)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.small)
                                        }
                                    }
                                    if let st {
                                        downloadStatusView(st)
                                    }
                                }
                                .padding(12)
                                .background(HerdrColors.background)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(HerdrColors.border, lineWidth: 1))
                                .cornerRadius(12)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(HerdrColors.surface.ignoresSafeArea())
            .navigationTitle("下载远端文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func downloadStatusView(_ state: RemoteDownloadState) -> some View {
        switch state {
        case .downloading(let p):
            if let p {
                ProgressView(value: p).tint(HerdrColors.accent)
            } else {
                ProgressView().tint(HerdrColors.accent)
            }
        case .done(_, let name):
            Text("✓ 已下载 \(name)，点右上按钮可保存至「文件」或分享")
                .font(.caption2)
                .foregroundColor(HerdrColors.green)
        case .failed(let err):
            Text("失败: \(err)")
                .font(.caption2)
                .foregroundColor(HerdrColors.red)
        }
    }
}
