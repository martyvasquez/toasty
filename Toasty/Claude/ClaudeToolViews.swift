import AppKit
import SwiftUI

/// How Claude Code's tools are summarized in a conversation.
enum ClaudeToolInfo {
    static func displayName(_ tool: String) -> String {
        if tool.hasPrefix("mcp__") {
            let parts = tool.split(separator: "_", omittingEmptySubsequences: true)
            // mcp__server__tool
            if parts.count >= 3 { return "\(parts[1]) · \(parts[2...].joined(separator: "_"))" }
        }
        switch tool {
        case "Task", "Agent": return "Agent"
        case "MultiEdit": return "Edit"
        case "NotebookEdit": return "Edit Notebook"
        case "BashOutput": return "Shell Output"
        case "KillShell", "KillBash": return "Kill Shell"
        default: return tool
        }
    }

    static func icon(_ tool: String) -> String {
        switch tool {
        case "Bash", "BashOutput", "KillShell", "KillBash": "terminal"
        case "Read": "doc.text"
        case "Edit", "MultiEdit", "NotebookEdit": "pencil"
        case "Write": "square.and.pencil"
        case "Glob", "Grep", "LS": "magnifyingglass"
        case "WebFetch", "WebSearch": "globe"
        case "Task", "Agent": "person.2"
        case "Skill": "wand.and.stars"
        case "ExitPlanMode": "list.bullet.clipboard"
        case "AskUserQuestion": "questionmark.bubble"
        default: tool.hasPrefix("mcp__") ? "puzzlepiece.extension" : "wrench.and.screwdriver"
        }
    }

    /// One-line summary of a call's input, like the CLI's `Tool(summary)`.
    static func summary(_ tool: String, _ input: [String: Any], cwd: String) -> String {
        func str(_ k: String) -> String? { input[k] as? String }
        func rel(_ p: String?) -> String? {
            guard let p else { return nil }
            if p.hasPrefix(cwd + "/") { return String(p.dropFirst(cwd.count + 1)) }
            let home = NSHomeDirectory()
            if p.hasPrefix(home + "/") { return "~/" + p.dropFirst(home.count + 1) }
            return p
        }
        switch tool {
        case "Bash": return str("command").map { $0.replacingOccurrences(of: "\n", with: " ⏎ ") } ?? ""
        case "Read", "Edit", "MultiEdit", "Write": return rel(str("file_path")) ?? ""
        case "NotebookEdit": return rel(str("notebook_path")) ?? ""
        case "Glob": return [str("pattern"), str("path").flatMap(rel)].compactMap { $0 }.joined(separator: " in ")
        case "Grep": return [str("pattern").map { "\"\($0)\"" }, str("path").flatMap(rel)].compactMap { $0 }.joined(separator: " in ")
        case "WebFetch": return str("url") ?? ""
        case "WebSearch": return str("query") ?? ""
        case "Task", "Agent": return str("description") ?? str("subagent_type") ?? ""
        case "Skill": return str("skill") ?? str("command") ?? ""
        default:
            if let first = input.sorted(by: { $0.key < $1.key }).first(where: { $0.value is String }) {
                return "\(first.key): \(first.value)"
            }
            return ""
        }
    }

    static func isEdit(_ tool: String) -> Bool { ["Edit", "MultiEdit", "Write", "NotebookEdit"].contains(tool) }

    /// "Running", "Reading"… for the live step.
    static func activeVerb(_ tool: String) -> String {
        switch tool {
        case "Bash": "Running"
        case "Read": "Reading"
        case "Edit", "MultiEdit", "NotebookEdit": "Editing"
        case "Write": "Writing"
        case "Glob", "Grep", "LS": "Searching"
        case "WebFetch": "Fetching"
        case "WebSearch": "Searching the web for"
        case "Task", "Agent": "Running agent:"
        case "Skill": "Using skill"
        default: displayName(tool)
        }
    }

    /// One sentence for a run of finished tool calls: "Read 2 files, ran
    /// `npm test`, edited hello.py".
    static func headline(_ items: [ClaudeItem], cwd: String) -> String {
        var order: [String] = []
        var groups: [String: [ClaudeItem]] = [:]
        for item in items {
            let key: String
            switch item.toolName {
            case "Read": key = "read"
            case "Edit", "MultiEdit", "NotebookEdit": key = "edit"
            case "Write": key = "write"
            case "Bash", "BashOutput": key = "bash"
            case "Glob", "Grep", "LS": key = "search"
            case "WebFetch", "WebSearch": key = "web"
            case "Task", "Agent": key = "agent"
            // Loading a deferred tool is plumbing, not something Claude did.
            case "ToolSearch": continue
            default: key = "other:" + item.toolName
            }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        func files(_ list: [ClaudeItem]) -> [String] {
            Array(Set(list.map { (summary($0.toolName, $0.input, cwd: cwd) as NSString).lastPathComponent })).sorted()
        }
        func plural(_ n: Int, _ one: String, _ many: String) -> String { n == 1 ? "1 \(one)" : "\(n) \(many)" }
        let parts: [String] = order.map { key in
            let list = groups[key]!
            switch key {
            case "read":
                let f = files(list)
                return f.count == 1 ? "read \(f[0])" : "read \(plural(f.count, "file", "files"))"
            case "edit":
                let f = files(list)
                return f.count == 1 ? "edited \(f[0])" : "edited \(plural(f.count, "file", "files"))"
            case "write":
                let f = files(list)
                return f.count == 1 ? "wrote \(f[0])" : "wrote \(plural(f.count, "file", "files"))"
            case "bash":
                if list.count == 1 {
                    let cmd = summary("Bash", list[0].input, cwd: cwd)
                    return readable(cmd) ? "ran " + cmd : "ran a command"
                }
                return "ran \(plural(list.count, "command", "commands"))"
            case "search": return list.count == 1 ? "searched for \(summary(list[0].toolName, list[0].input, cwd: cwd))" : "searched \(list.count) times"
            case "web": return list.count == 1 ? "looked up \(summary(list[0].toolName, list[0].input, cwd: cwd))" : "looked up \(list.count) pages"
            case "agent": return list.count == 1 ? "ran an agent" : "ran \(list.count) agents"
            default:
                let name = displayName(String(key.dropFirst(6)))
                return list.count == 1 ? "used \(name)" : "used \(name) \(list.count) times"
            }
        }
        let s = parts.isEmpty ? "loaded tools" : parts.joined(separator: ", ")
        return s.prefix(1).uppercased() + s.dropFirst()
    }

    /// A command short and plain enough to read in a sentence (`npm test`,
    /// `git status`), not a script: no lines, no `cd … &&`, no `VAR=` prefix.
    static func readable(_ cmd: String) -> Bool {
        guard !cmd.isEmpty, cmd.count <= 32, !cmd.contains("⏎"), !cmd.hasPrefix("cd ") else { return false }
        if [" && ", "; ", " -c ", "<<"].contains(where: cmd.contains) { return false }
        return cmd.range(of: #"^\w+="#, options: .regularExpression) == nil
    }

    /// Lines added and removed by a run's edits and new files.
    static func lineCounts(_ items: [ClaudeItem]) -> (added: Int, removed: Int) {
        var added = 0, removed = 0
        for item in items where isEdit(item.toolName) && item.result != nil && !item.resultIsError {
            for (c, _) in patchLines(item.toolUseResult) ?? diffLines(item.toolName, item.input) {
                if c == "+" { added += 1 } else if c == "-" { removed += 1 }
            }
        }
        return (added, removed)
    }

    static func pretty(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return "\(value)" }
        return s
    }

    static func duration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let m = seconds / 60, s = seconds % 60
        if m < 60 { return s == 0 ? "\(m)m" : "\(m)m \(s)s" }
        return "\(m / 60)h \(m % 60)m"
    }

    static func describeAssistantError(_ error: String) -> String {
        switch error {
        case "authentication_failed": "Claude Code isn't logged in. Run `claude` in the terminal (or `/login`) to sign in."
        case "billing_error": "There's a billing problem with your Claude account."
        case "rate_limit": "Rate limited. Claude Code will retry, or try again shortly."
        case "invalid_request": "The request was invalid. If it keeps happening, sign in again: run `claude` in the terminal (or `/login`)."
        case "server_error": "Anthropic's API had a server error."
        default: "Error: \(error)"
        }
    }

    /// Unified-diff-style lines for an edit's input.
    static func diffLines(_ tool: String, _ input: [String: Any]) -> [(Character, String)] {
        func lines(_ s: String?) -> [String] { (s ?? "").components(separatedBy: "\n") }
        var out: [(Character, String)] = []
        switch tool {
        case "Edit":
            out += lines(input["old_string"] as? String).map { ("-", $0) }
            out += lines(input["new_string"] as? String).map { ("+", $0) }
        case "MultiEdit":
            for (i, e) in (input["edits"] as? [[String: Any]] ?? []).enumerated() {
                if i > 0 { out.append(("@", "…")) }
                out += lines(e["old_string"] as? String).map { ("-", $0) }
                out += lines(e["new_string"] as? String).map { ("+", $0) }
            }
        case "Write":
            out += lines(input["content"] as? String).map { ("+", $0) }
        default:
            break
        }
        return out
    }

    /// Diff lines from Claude Code's structured patch (`tool_use_result`),
    /// which has real context lines and line numbers.
    static func patchLines(_ result: Any?) -> [(Character, String)]? {
        guard let r = result as? [String: Any], let hunks = r["structuredPatch"] as? [[String: Any]], !hunks.isEmpty else { return nil }
        var out: [(Character, String)] = []
        for (i, h) in hunks.enumerated() {
            if i > 0 { out.append(("@", "…")) }
            for l in h["lines"] as? [String] ?? [] {
                guard let c = l.first else { out.append((" ", "")); continue }
                out.append(("+-".contains(c) ? c : " ", String(l.dropFirst())))
            }
        }
        return out
    }
}

// MARK: - Tool activity

/// Consecutive tool calls as one quiet line, like a sentence of what Claude
/// did ("Read 2 files, ran `npm test` · 1 failed"); click for the full list.
/// While working, the line follows the live step. Edit diffs and images
/// Claude looked at stay in view below it: they're the substance. Failed
/// calls are only counted: Claude usually tries again, and the list has
/// the error.
struct ClaudeToolGroup: View {
    let items: [ClaudeItem]
    let cwd: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            headlineButton
            if expanded {
                ClaudeToolList(items: items, cwd: cwd)
                    .transition(.opacity)
            } else {
                // What matters without opening it: images looked at, diffs of edits made.
                let images = items.filter { !$0.resultIsError }.flatMap(\.images)
                if !images.isEmpty { ClaudeToolImages(images: images) }
                ForEach(items.filter(showsInline)) { item in
                    ClaudeToolInlineResult(item: item, cwd: cwd)
                }
            }
        }
    }

    private var headlineButton: some View {
        ClaudeDisclosureLine(expanded: $expanded, running: running != nil, icon: "list.bullet") {
            HStack(spacing: Theme.Space.s - 1) {
                Text(headline)
                    .layoutPriority(1)
                if let r = running, let elapsed = r.elapsed {
                    Text(ClaudeToolInfo.duration(Int(elapsed)))
                        .font(.toasty(Theme.Size.meta).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if running == nil {
                    let counts = ClaudeToolInfo.lineCounts(items)
                    if counts.added > 0 || counts.removed > 0 {
                        HStack(spacing: Theme.Space.xs) {
                            if counts.added > 0 { Text("+\(counts.added)").foregroundStyle(Color(nsColor: .systemGreen)) }
                            if counts.removed > 0 { Text("−\(counts.removed)").foregroundStyle(Color(nsColor: .systemRed)) }
                        }
                        .font(.toasty(Theme.Size.meta).monospacedDigit())
                    }
                    if failures > 0 {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.toasty(Theme.Size.caption))
                            .foregroundStyle(Color(nsColor: .systemOrange))
                    }
                }
            }
        }
        .accessibilityLabel(headline)
        .accessibilityHint(expanded ? "Hide details" : "Show details")
    }

    /// The tool still running, if any.
    private var running: ClaudeItem? { items.last { $0.result == nil && !$0.finalized } ?? items.last { $0.result == nil } }

    private var failures: Int { items.filter { $0.result != nil && $0.resultIsError }.count }

    private func showsInline(_ item: ClaudeItem) -> Bool {
        // Changes to existing files, not whole new files (those are one click away).
        item.result != nil && !item.resultIsError && ["Edit", "MultiEdit"].contains(item.toolName)
    }

    /// "Read 2 files, ran `npm test` · 1 failed", or the live step while working.
    private var headline: String {
        if let r = running {
            let s = ClaudeToolInfo.summary(r.toolName, r.input, cwd: cwd)
            return ClaudeToolInfo.activeVerb(r.toolName) + (s.isEmpty ? "…" : " " + s)
        }
        let base = ClaudeToolInfo.headline(items, cwd: cwd)
        guard failures > 0 else { return base }
        let rejected = items.allSatisfy { !$0.resultIsError || $0.result == "You rejected this." }
        return base + " · " + (items.count == 1 ? (rejected ? "rejected" : "failed")
                                : "\(failures) " + (rejected ? "rejected" : "failed"))
    }
}

/// Images a run of tools looked at (a screenshot Claude read): click one
/// to see it whole.
struct ClaudeToolImages: View {
    let images: [NSImage]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.s) {
                ForEach(Array(images.enumerated()), id: \.offset) { _, image in
                    let size = Self.fit(image.size)
                    Image(nsImage: image).resizable().interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                            .strokeBorder(Color.claudeSeparator, lineWidth: 0.5))
                        .contentShape(Rectangle())
                        .onTapGesture { ImageViewer.shared.show(image) }
                        .help("Show Image")
                }
            }
        }
        .scrollDisabled(images.count == 1)
    }

    /// At most 160 points tall and 360 wide, never enlarged.
    static func fit(_ s: NSSize) -> CGSize {
        guard s.width > 0, s.height > 0 else { return CGSize(width: 160, height: 160) }
        let scale = min(1, 160 / s.height, 360 / s.width)
        return CGSize(width: s.width * scale, height: s.height * scale)
    }
}

/// A finished edit shown under the group's line: its file and diff.
struct ClaudeToolInlineResult: View {
    @ObservedObject var item: ClaudeItem
    let cwd: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ClaudeToolInfo.summary(item.toolName, item.input, cwd: cwd))
                .font(.toasty(Theme.Size.meta, design: .monospaced))
                .foregroundStyle(.tertiary)
            ClaudeDiffView(lines: ClaudeToolInfo.patchLines(item.toolUseResult)
                ?? ClaudeToolInfo.diffLines(item.toolName, item.input), maxLines: 12)
        }
    }
}

/// Consecutive tool calls in one rounded container, one row each,
/// like a list in Xcode's navigator (the expanded tool group).
struct ClaudeToolList: View {
    let items: [ClaudeItem]
    let cwd: String

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                if i > 0 {
                    Rectangle().fill(Color.claudeSeparator.opacity(0.6)).frame(height: 0.5).padding(.leading, 36)
                }
                ClaudeToolRow(item: item, cwd: cwd)
            }
        }
        .claudeTranscriptCard(padding: 0)
    }
}

/// A tool call: icon, name and a one-line summary; click to expand the full
/// input and result.
struct ClaudeToolRow: View {
    @ObservedObject var item: ClaudeItem
    let cwd: String
    var nested = false
    @State private var expanded = false
    @State private var hovering = false

    private var isEdit: Bool { ["Edit", "MultiEdit", "Write"].contains(item.toolName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                HStack(spacing: 9) {
                    statusIcon
                    Text(ClaudeToolInfo.displayName(item.toolName))
                        .font(.toasty(Theme.Size.control, .semibold))
                        .foregroundStyle(.primary)
                    Text(ClaudeToolInfo.summary(item.toolName, item.input, cwd: cwd))
                        .font(.toasty(Theme.Size.meta, design: item.toolName == "Bash" ? .monospaced : .default))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if let elapsed = item.elapsed, item.result == nil {
                        Text(ClaudeToolInfo.duration(Int(elapsed)))
                            .font(.toasty(Theme.Size.caption).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.toasty(Theme.Glyph.small, .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .opacity(hovering || expanded ? 1 : 0)
                }
                .padding(.horizontal, nested ? 0 : 10)
                .frame(height: nested ? 24 : 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }

            Group {
                // The diff shows once the edit is made (while it waits for
                // permission, the prompt below shows it).
                if isEdit, !expanded, item.result != nil {
                    ClaudeDiffView(lines: ClaudeToolInfo.patchLines(item.toolUseResult)
                        ?? ClaudeToolInfo.diffLines(item.toolName, item.input), maxLines: 12)
                }
                if !item.children.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(expanded ? item.children : Array(item.children.suffix(3))) { child in
                            ClaudeToolRow(item: child, cwd: cwd, nested: true)
                        }
                        if !expanded && item.children.count > 3 {
                            Text("\(item.children.count - 3) more tool uses")
                                .font(.toasty(Theme.Size.caption))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                        }
                    }
                }
                if expanded { details }
                if item.resultIsError, !expanded, let r = item.result {
                    // Not selectable: selectable text draws every line once
                    // clicked, over what follows. A click opens the row,
                    // whose Error block has all of it, selectable.
                    Text(r.trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.toasty(Theme.Size.meta, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .lineLimit(3)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation(.easeOut(duration: 0.18)) { expanded = true } }
                }
            }
            .padding(.leading, nested ? 26 : 36)
            .padding(.trailing, nested ? 0 : 10)
        }
        .padding(.bottom, nested ? 0 : (hasBody ? 10 : 0))
    }

    private var hasBody: Bool {
        (isEdit && !expanded && item.result != nil) || !item.children.isEmpty
            || expanded || (item.resultIsError && item.result != nil)
    }

    @ViewBuilder private var statusIcon: some View {
        ZStack {
            if item.result == nil {
                ProgressView().controlSize(.mini).scaleEffect(0.75)
            } else if item.resultIsError {
                Image(systemName: "xmark")
                    .font(.toasty(Theme.Glyph.small, .semibold))
                    .foregroundStyle(Color(nsColor: .systemRed))
            } else {
                Image(systemName: ClaudeToolInfo.icon(item.toolName))
                    .font(.toasty(Theme.Size.caption, .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 17, height: 17)
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isEdit {
                ClaudeDiffView(lines: ClaudeToolInfo.patchLines(item.toolUseResult)
                    ?? ClaudeToolInfo.diffLines(item.toolName, item.input), maxLines: nil)
            } else if item.toolName == "Bash", let cmd = item.input["command"] as? String {
                ClaudeCodeBlock(language: "bash", code: cmd, compact: true)
            } else if !item.input.isEmpty {
                ClaudeCodeBlock(language: "json", code: ClaudeToolInfo.pretty(item.input), compact: true)
            }
            if let result = item.result, !result.isEmpty, !(isEdit && !item.resultIsError) {
                ClaudeCodeBlock(
                    language: "text",
                    code: String(result.prefix(40_000)) + (result.count > 40_000 ? "\n… (truncated)" : ""),
                    compact: true, title: item.resultIsError ? "Error" : "Output")
            }
        }
    }
}

// MARK: - Diff

struct ClaudeDiffView: View {
    let lines: [(Character, String)]
    let maxLines: Int?

    var body: some View {
        let shown = maxLines.map { Array(lines.prefix($0)) } ?? lines
        VStack(alignment: .leading, spacing: 0) {
            ClaudeRichText(text: attributed(shown), insets: NSSize(width: 0, height: 6))
            if let maxLines, lines.count > maxLines {
                Text("\(lines.count - maxLines) more lines")
                    .font(.toasty(Theme.Size.caption))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            }
        }
        .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).fill(Color.claudeBackground))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).strokeBorder(Theme.Stroke.border))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
    }

    private func attributed(_ lines: [(Character, String)]) -> NSAttributedString {
        let s = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: Theme.Size.meta, weight: .regular)
        let para = NSMutableParagraphStyle()
        para.firstLineHeadIndent = 8
        para.headIndent = 22
        for (i, (kind, text)) in lines.enumerated() {
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: para]
            switch kind {
            case "+":
                attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.14)
            case "-":
                attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.14)
            case "@":
                attrs[.foregroundColor] = NSColor.tertiaryLabelColor
            default:
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            }
            let marker = NSAttributedString(string: kind == "@" ? "  " : "\(kind) ", attributes: attrs.merging(
                [.foregroundColor: kind == "+" ? NSColor.systemGreen : kind == "-" ? NSColor.systemRed : NSColor.tertiaryLabelColor],
                uniquingKeysWith: { $1 }))
            s.append(marker)
            // Pad so the line's background runs the full width.
            s.append(NSAttributedString(string: text + (i < lines.count - 1 ? "\n" : ""), attributes: attrs))
        }
        return s
    }
}

// MARK: - Code block

/// A fenced code block, Bear-quiet: a soft rounded box, the code at
/// a comfortable line height, and nothing else until you hover; then its
/// language, Copy, and (for shell code) Run in Terminal, which pastes it into
/// the terminal sidebar ready to run.
struct ClaudeCodeBlock: View {
    let language: String
    let code: String
    var compact = false
    var title: String?
    var onRun: ((String) -> Void)?
    @State private var copied = false
    @State private var hovering = false

    static let shellLanguages: Set<String> = ["sh", "bash", "zsh", "shell", "console", "fish", "terminal", ""]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title)
                    .font(.toasty(Theme.Size.caption, .medium))
                    .foregroundStyle(.secondary)
            }
            ClaudeRichText(
                text: ClaudeSyntax.highlight(
                    code, language: language,
                    font: .monospacedSystemFont(ofSize: compact ? Theme.Size.meta : ClaudeTypography.codeSize, weight: .regular)),
                insets: NSSize(width: compact ? 11 : ClaudeTypography.codeBlockPadding, height: compact ? 7 : 10))
                .background(RoundedRectangle(cornerRadius: compact ? Theme.Radius.row : Theme.Radius.card, style: .continuous)
                    .fill(Theme.Fill.faint))
                .overlay(RoundedRectangle(cornerRadius: compact ? Theme.Radius.row : Theme.Radius.card, style: .continuous)
                    .strokeBorder(Theme.Stroke.border, lineWidth: 0.5))
                .overlay(alignment: .topTrailing) {
                    if hovering { controls.padding(6).transition(.opacity) }
                }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }

    private var controls: some View {
        HStack(spacing: 2) {
            if !compact, !language.isEmpty {
                Text(language)
                    .font(.toasty(Theme.Size.caption, .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 6)
            }
            if let onRun, Self.shellLanguages.contains(language.lowercased()) {
                chip("terminal", "Run in Terminal") { onRun(code) }
                    .tooltip("Run in Terminal", detail: "Pastes it into the terminal, ready to run.")
            }
            chip(copied ? "checkmark" : "square.on.square", copied ? "Copied" : "Copy") { copy() }
        }
        .padding(2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).strokeBorder(Theme.Stroke.border))
    }

    private func chip(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .font(.toasty(Theme.Size.caption, .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

/// A Markdown table with Bear's rounded outline around the grid.
struct ClaudeTableBlock: View {
    let text: NSAttributedString

    var body: some View {
        ClaudeRichText(text: text)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.Stroke.border, lineWidth: 0.5))
    }
}
