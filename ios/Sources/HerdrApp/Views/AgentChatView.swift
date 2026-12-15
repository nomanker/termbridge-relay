import SwiftUI
import UIKit

struct AgentChatView: View {
    let viewer: PaneViewerState
    let onSwitchToTerminal: () -> Void
    let onLoadMore: () -> Void
    let onClickFile: (String) -> Void
    let onClickUrl: (String) -> Void

    @State private var hasInitialScrolled = false
    @State private var copiedToast: String? = nil

    private var snap: AgentChatSnapshot? { viewer.chatSnapshot }
    private var providerTitle: String {
        let p = snap?.provider.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return p.isEmpty ? "Agent" : p.uppercased()
    }

    private var scrollTriggerKey: String {
        let last = snap?.messages.last
        let lastId = last?.id ?? ""
        let blockCount = last?.blocks.count ?? 0
        let lastBlockHash = last?.blocks.last?.hashValue ?? 0
        return "\(viewer.pane.paneId)|\(snap?.messages.count ?? 0)|\(lastId)|\(blockCount)|\(lastBlockHash)|\(viewer.pendingChatMessage ?? "")|\(snap?.agentStatus ?? "")"
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if viewer.chatLoading && snap == nil {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView().tint(HerdrColors.accent)
                    Text("正在读取对话记录…")
                        .font(.caption)
                        .foregroundColor(HerdrColors.textSecondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if snap == nil || snap?.state == "unsupported" || snap?.state == "unavailable" {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "terminal")
                        .font(.system(size: 32))
                        .foregroundColor(HerdrColors.textSecondary)
                    Text(snap?.reason ?? "当前会话暂不支持对话视图，请切回终端视图")
                        .font(.subheadline)
                        .foregroundColor(HerdrColors.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Button("切回终端视图", action: onSwitchToTerminal)
                        .buttonStyle(.borderedProminent)
                        .tint(HerdrColors.accent)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snap {
                ScrollViewReader { proxy in
                    ZStack(alignment: .bottomTrailing) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                if snap.agentStatus.lowercased() == "blocked" {
                                    Button(action: onSwitchToTerminal) {
                                        HStack(spacing: 8) {
                                            Image(systemName: "exclamationmark.triangle.fill")
                                                .foregroundColor(HerdrColors.amber)
                                            Text("Agent 正在等待确认或选择 — 点此切回终端操作")
                                                .font(.caption.weight(.medium))
                                                .foregroundColor(HerdrColors.amber)
                                                .multilineTextAlignment(.leading)
                                            Spacer()
                                        }
                                        .padding(10)
                                        .background(HerdrColors.amber.opacity(0.16))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.amber.opacity(0.5), lineWidth: 1))
                                        .cornerRadius(10)
                                    }
                                    .buttonStyle(.plain)
                                }

                                if snap.hasMore {
                                    HStack {
                                        Spacer()
                                        Button(action: onLoadMore) {
                                            Text("↑ 加载更早对话（当前 \(snap.messages.count)/\(snap.total)）")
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
                                }

                                if snap.messages.isEmpty && viewer.pendingChatMessage == nil {
                                    VStack(spacing: 6) {
                                        Text("\(providerTitle) 新对话已就绪")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundColor(HerdrColors.textPrimary)
                                        Text("直接在下方输入框发消息即可开始对话")
                                            .font(.caption)
                                            .foregroundColor(HerdrColors.textSecondary)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 48)
                                } else {
                                    ForEach(snap.messages) { message in
                                        ChatMessageRow(
                                            message: message,
                                            fontSize: viewer.fontSize,
                                            onClickFile: onClickFile,
                                            onClickUrl: onClickUrl,
                                            onCopyCode: {
                                                UIPasteboard.general.string = $0
                                                showCopiedToast("已复制代码")
                                            }
                                        )
                                    }
                                }

                                if let pending = viewer.pendingChatMessage, !pending.isEmpty {
                                    HStack {
                                        Spacer(minLength: 44)
                                        VStack(alignment: .trailing, spacing: 4) {
                                            Text(pending)
                                                .font(.system(size: viewer.fontSize))
                                                .foregroundColor(HerdrColors.textPrimary)
                                                .textSelection(.enabled)
                                            Text("已送达终端，等待记录同步…")
                                                .font(.caption2)
                                                .foregroundColor(HerdrColors.accent.opacity(0.85))
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(HerdrColors.accent.opacity(0.22))
                                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.accent.opacity(0.45), lineWidth: 1))
                                        .cornerRadius(14)
                                    }
                                }

                                if snap.agentStatus.lowercased() == "working" {
                                    HStack(spacing: 8) {
                                        ProgressView()
                                            .tint(HerdrColors.amber)
                                            .scaleEffect(0.8)
                                        Text("\(providerTitle) 正在思考与执行中…")
                                            .font(.caption)
                                            .foregroundColor(HerdrColors.textSecondary)
                                    }
                                    .padding(.vertical, 6)
                                }

                                Color.clear.frame(height: 1).id("CHAT_BOTTOM")
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 12)
                        }
                        .onAppear {
                            scrollToBottom(proxy: proxy, animated: false)
                        }
                        .onChange(of: scrollTriggerKey) { _, _ in
                            scrollToBottom(proxy: proxy, animated: hasInitialScrolled)
                        }

                        Button {
                            withAnimation {
                                proxy.scrollTo("CHAT_BOTTOM", anchor: .bottom)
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

            if let toast = copiedToast {
                Text(toast)
                    .font(.caption.weight(.medium))
                    .foregroundColor(HerdrColors.background)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(HerdrColors.accent)
                    .clipShape(Capsule())
                    .padding(.trailing, 16)
                    .padding(.bottom, 50)
            }
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if animated {
                withAnimation(.easeOut(duration: 0.16)) {
                    proxy.scrollTo("CHAT_BOTTOM", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("CHAT_BOTTOM", anchor: .bottom)
            }
            hasInitialScrolled = true
        }
    }

    private func showCopiedToast(_ text: String) {
        copiedToast = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if copiedToast == text { copiedToast = nil }
        }
    }
}

private struct ChatMessageRow: View {
    let message: AgentChatMessage
    let fontSize: CGFloat
    let onClickFile: (String) -> Void
    let onClickUrl: (String) -> Void
    let onCopyCode: (String) -> Void

    var body: some View {
        switch message.role.lowercased() {
        case "user":
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, block in
                        if case .text(let text) = block {
                            MarkdownTextView(
                                text: text,
                                fontSize: fontSize,
                                onClickFile: onClickFile,
                                onClickUrl: onClickUrl,
                                onCopyCode: onCopyCode
                            )
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(HerdrColors.accent.opacity(0.22))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.accent.opacity(0.45), lineWidth: 1))
                .cornerRadius(14)
                .frame(maxWidth: 330, alignment: .trailing)
            }

        case "system":
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(message.blocks.enumerated()), id: \.offset) { _, block in
                    if case .text(let text) = block {
                        Text(text)
                            .font(.system(size: max(11, fontSize - 1)))
                            .foregroundColor(HerdrColors.red)
                            .textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(HerdrColors.red.opacity(0.14))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.red.opacity(0.4), lineWidth: 1))
            .cornerRadius(10)

        default:
            let groups = AgentChatParser.groupAssistantBlocks(message.blocks, messageId: message.id)
            let toolsOnly = groups.allSatisfy {
                if case .tools = $0 { return true }
                return false
            }
            if toolsOnly {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(groups) { group in
                        if case .tools(_, let tools) = group {
                            ToolCallGroupChip(tools: tools, fontSize: fontSize)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(groups) { group in
                        switch group {
                        case .text(_, let text):
                            MarkdownTextView(
                                text: text,
                                fontSize: fontSize,
                                onClickFile: onClickFile,
                                onClickUrl: onClickUrl,
                                onCopyCode: onCopyCode
                            )
                        case .tools(_, let tools):
                            ToolCallGroupChip(tools: tools, fontSize: fontSize)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(HerdrColors.surface)
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(HerdrColors.border, lineWidth: 1))
                .cornerRadius(14)
            }
        }
    }
}

private struct ToolCallGroupChip: View {
    let tools: [AgentChatToolCall]
    let fontSize: CGFloat
    @State private var expanded = false

    var body: some View {
        if tools.count == 1, let single = tools.first {
            ToolCallChip(tool: single, fontSize: fontSize)
        } else {
            let doneCount = tools.filter(\.done).count
            let allDone = doneCount == tools.count
            let distinctNames = Array(NSOrderedSet(array: tools.map(\.name)).compactMap { $0 as? String })
            let namePreview = distinctNames.prefix(3).joined(separator: "、") + (distinctNames.count > 3 ? "…" : "")
            let title = allDone
                ? "已执行 \(tools.count) 个工具（\(namePreview)）"
                : "执行工具中（\(doneCount)/\(tools.count)）· \(namePreview)"

            VStack(alignment: .leading, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: allDone ? "checkmark.circle.fill" : "clock.fill")
                            .font(.caption)
                            .foregroundColor(allDone ? HerdrColors.green : HerdrColors.amber)
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.textSecondary)
                        Text(title)
                            .font(.system(size: max(11, fontSize - 1), weight: .medium))
                            .foregroundColor(HerdrColors.textPrimary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                }
                .buttonStyle(.plain)

                if expanded {
                    Divider().background(HerdrColors.border)
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(tools) { tool in
                            ToolCallChip(tool: tool, fontSize: fontSize)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
            }
            .background(HerdrColors.surfaceElevated.opacity(0.85))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(HerdrColors.border, lineWidth: 1))
            .cornerRadius(10)
        }
    }
}

private struct ToolCallChip: View {
    let tool: AgentChatToolCall
    let fontSize: CGFloat
    @State private var expanded = false

    private var hasDetails: Bool {
        !(tool.args ?? "").isEmpty || !(tool.output ?? "").isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasDetails {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        expanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: tool.done ? "checkmark.circle.fill" : "clock.fill")
                        .font(.caption)
                        .foregroundColor(tool.done ? HerdrColors.green : HerdrColors.amber)
                    Image(systemName: "wrench")
                        .font(.caption2)
                        .foregroundColor(HerdrColors.textSecondary)
                    Text(tool.summary)
                        .font(.system(size: max(10.5, fontSize - 1.5), design: .monospaced))
                        .foregroundColor(HerdrColors.textPrimary)
                        .lineLimit(expanded ? 4 : 1)
                    Spacer()
                    if hasDetails {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundColor(HerdrColors.textSecondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
            }
            .buttonStyle(.plain)

            if expanded && hasDetails {
                VStack(alignment: .leading, spacing: 6) {
                    if let args = tool.args, !args.isEmpty {
                        Text("参数")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(HerdrColors.textSecondary)
                        Text(args)
                            .font(.system(size: max(10, fontSize - 2), design: .monospaced))
                            .foregroundColor(HerdrColors.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                            .background(HerdrColors.background)
                            .cornerRadius(6)
                    }
                    if let output = tool.output, !output.isEmpty {
                        Text("输出")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(HerdrColors.textSecondary)
                        Text(output)
                            .font(.system(size: max(10, fontSize - 2), design: .monospaced))
                            .foregroundColor(HerdrColors.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                            .background(HerdrColors.background)
                            .cornerRadius(6)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 8)
            }
        }
        .background(HerdrColors.surfaceElevated.opacity(0.65))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(HerdrColors.border.opacity(0.85), lineWidth: 1))
        .cornerRadius(9)
    }
}

// MARK: - Lightweight Native Markdown Renderer

private enum MdBlock: Identifiable {
    case code(id: Int, lang: String, content: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case heading(id: Int, level: Int, text: String)
    case quote(id: Int, text: String)
    case listItem(id: Int, marker: String, text: String)
    case rule(id: Int)
    case paragraph(id: Int, text: String)

    var id: Int {
        switch self {
        case .code(let id, _, _),
             .table(let id, _, _),
             .heading(let id, _, _),
             .quote(let id, _),
             .listItem(let id, _, _),
             .rule(let id),
             .paragraph(let id, _):
            return id
        }
    }
}

private struct MarkdownTextView: View {
    let text: String
    let fontSize: CGFloat
    let onClickFile: (String) -> Void
    let onClickUrl: (String) -> Void
    let onCopyCode: (String) -> Void

    var body: some View {
        let blocks = Self.parseBlocks(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks) { block in
                switch block {
                case .code(_, let lang, let content):
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(lang.isEmpty ? "code" : lang)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(HerdrColors.textSecondary)
                            Spacer()
                            Button {
                                onCopyCode(content)
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption2)
                                    .foregroundColor(HerdrColors.accent)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(HerdrColors.surfaceElevated)

                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(content)
                                .font(.system(size: max(11, fontSize - 1), design: .monospaced))
                                .foregroundColor(HerdrColors.textPrimary)
                                .textSelection(.enabled)
                                .padding(10)
                        }
                    }
                    .background(HerdrColors.background)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(HerdrColors.border, lineWidth: 1))
                    .cornerRadius(8)

                case .table(_, let headers, let rows):
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                    Text(Self.inlineAttributed(h))
                                        .font(.system(size: max(11, fontSize - 1), weight: .semibold))
                                        .foregroundColor(HerdrColors.textPrimary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)
                                        .frame(minWidth: 72, alignment: .leading)
                                }
                            }
                            .background(HerdrColors.surfaceElevated)
                            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                                Divider().background(HerdrColors.border)
                                HStack(spacing: 0) {
                                    ForEach(0..<max(headers.count, row.count), id: \.self) { cIdx in
                                        let cell = cIdx < row.count ? row[cIdx] : ""
                                        Text(Self.inlineAttributed(cell))
                                            .font(.system(size: max(11, fontSize - 1)))
                                            .foregroundColor(HerdrColors.textPrimary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 5)
                                            .frame(minWidth: 72, alignment: .leading)
                                    }
                                }
                                .background(rIdx % 2 == 0 ? HerdrColors.background : HerdrColors.surface.opacity(0.6))
                            }
                        }
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(HerdrColors.border, lineWidth: 1))
                        .cornerRadius(8)
                    }

                case .heading(_, let level, let hText):
                    let hSize = fontSize + (level == 1 ? 4 : (level == 2 ? 2.5 : 1))
                    Text(Self.inlineAttributed(hText))
                        .font(.system(size: hSize, weight: .bold))
                        .foregroundColor(HerdrColors.textPrimary)
                        .textSelection(.enabled)
                        .padding(.top, 2)

                case .quote(_, let qText):
                    HStack(alignment: .top, spacing: 8) {
                        Rectangle()
                            .fill(HerdrColors.accent.opacity(0.65))
                            .frame(width: 3)
                        Text(Self.inlineAttributed(qText))
                            .font(.system(size: fontSize))
                            .foregroundColor(HerdrColors.textSecondary)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 2)

                case .listItem(_, let marker, let itemText):
                    HStack(alignment: .top, spacing: 6) {
                        Text(marker)
                            .font(.system(size: fontSize, weight: .semibold))
                            .foregroundColor(HerdrColors.accent)
                        Text(Self.inlineAttributed(itemText))
                            .font(.system(size: fontSize))
                            .foregroundColor(HerdrColors.textPrimary)
                            .textSelection(.enabled)
                    }

                case .rule:
                    Divider().background(HerdrColors.border).padding(.vertical, 3)

                case .paragraph(_, let pText):
                    Text(Self.inlineAttributed(pText))
                        .font(.system(size: fontSize))
                        .foregroundColor(HerdrColors.textPrimary)
                        .lineSpacing(fontSize * 0.28)
                        .textSelection(.enabled)
                }
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            if let remotePath = FilePathDetector.extractRemotePath(fromLink: url) {
                onClickFile(remotePath)
                return .handled
            }
            if url.scheme?.lowercased() == "file" {
                let raw = url.path
                if !raw.isEmpty {
                    onClickFile(raw)
                    return .handled
                }
            }
            let abs = url.absoluteString
            if DevUrlPolicy.isHttpUrl(abs) {
                onClickUrl(abs)
                return .handled
            }
            return .systemAction
        })
    }

    private static func inlineAttributed(_ raw: String) -> AttributedString {
        // Rewrite file:// links to tbfile:// so SwiftUI OpenURLAction routes them safely
        var preprocessed = raw
        if let regex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(file://([^)#\s]+)(?:#[^)\s]*)?\)"#) {
            let ns = preprocessed as NSString
            let matches = regex.matches(in: preprocessed, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                let label = ns.substring(with: m.range(at: 1))
                let path = ns.substring(with: m.range(at: 2))
                let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
                let replacement = "[\(label)](tbfile://open?path=\(encoded))"
                preprocessed = (preprocessed as NSString).replacingCharacters(in: m.range, with: replacement)
            }
        }

        if let parsed = try? AttributedString(
            markdown: preprocessed,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return FilePathDetector.attachLinks(to: parsed)
        }
        return FilePathDetector.attachLinks(to: AttributedString(raw))
    }

    private static func parseBlocks(_ raw: String) -> [MdBlock] {
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [MdBlock] = []
        var nextId = 0
        var i = 0

        func bump() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.code(id: bump(), lang: lang, content: codeLines.joined(separator: "\n")))
                continue
            }

            // GFM table check
            if trimmed.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rl = lines[i].trimmingCharacters(in: .whitespaces)
                    if rl.isEmpty || !rl.contains("|") { break }
                    rows.append(splitTableRow(rl))
                    i += 1
                }
                blocks.append(.table(id: bump(), headers: headers, rows: rows))
                continue
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.rule(id: bump()))
                i += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                blocks.append(.heading(id: bump(), level: 3, text: String(trimmed.dropFirst(4))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                blocks.append(.heading(id: bump(), level: 2, text: String(trimmed.dropFirst(3))))
                i += 1
                continue
            }
            if trimmed.hasPrefix("# ") {
                blocks.append(.heading(id: bump(), level: 1, text: String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                var qLines: [String] = []
                while i < lines.count {
                    let ql = lines[i].trimmingCharacters(in: .whitespaces)
                    guard ql.hasPrefix(">") else { break }
                    qLines.append(String(ql.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                blocks.append(.quote(id: bump(), text: qLines.joined(separator: "\n")))
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                blocks.append(.listItem(id: bump(), marker: "•", text: String(trimmed.dropFirst(2))))
                i += 1
                continue
            }

            if let match = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                let marker = String(trimmed[match]).trimmingCharacters(in: .whitespaces)
                let rest = String(trimmed[match.upperBound...])
                blocks.append(.listItem(id: bump(), marker: marker, text: rest))
                i += 1
                continue
            }

            var paraLines: [String] = [line]
            i += 1
            while i < lines.count {
                let next = lines[i]
                let nt = next.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty || nt.hasPrefix("```") || nt.hasPrefix("#") || nt.hasPrefix(">")
                    || nt.hasPrefix("- ") || nt.hasPrefix("* ") || nt.hasPrefix("• ")
                    || nt == "---" || nt == "***" || nt == "___"
                    || (nt.contains("|") && i + 1 < lines.count && isTableSeparator(lines[i + 1]))
                    || nt.range(of: #"^\d+\.\s+"#, options: .regularExpression) != nil {
                    break
                }
                paraLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(id: bump(), text: paraLines.joined(separator: "\n")))
        }

        return blocks
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("|") && t.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        return trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
