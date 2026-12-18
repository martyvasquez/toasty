import AppKit
import Combine
import SwiftUI

/// Find in a conversation (Edit ▸ Find, ⌘F): a bar at the top of the
/// conversation, every match highlighted where it's drawn, ⌘G / ⇧⌘G (or
/// Return / Shift-Return in the field) from one to the next.
///
/// It searches the text the transcript shows (the rendered replies, your
/// messages, code, tables, errors, and tools or thinking that are open),
/// as a browser's find does: what's collapsed isn't searched. Matching
/// ignores case and accents.
@MainActor
final class ClaudeFind: ObservableObject {
    weak var conversation: ClaudeConversation?

    @Published private(set) var shown = false
    @Published var query = "" {
        didSet { if query != oldValue { queryChanged() } }
    }
    @Published private(set) var count = 0
    /// The match ⌘G moves from (an index into the matches, in reading order).
    @Published private(set) var current: Int?
    /// Bumped to put the cursor in the field (⌘F with the bar already open).
    @Published private(set) var focusToken = 0

    /// Sent before scrolling to a match: the transcript stops following
    /// new output, so it doesn't pull the view back to the end.
    let willSeek = PassthroughSubject<Void, Never>()
    /// Sent when a search starts, with what's searched for: the transcript
    /// lays out earlier rows (behind Show Earlier) when one of them has it,
    /// so they're searched too.
    let wantsAllRows = PassthroughSubject<String, Never>()

    private struct Match {
        weak var view: ClaudeOutputTextView?
        let range: NSRange
    }
    private var matches: [Match] = []
    /// Views with highlights drawn, to clear them.
    private let highlighted = NSHashTable<ClaudeOutputTextView>.weakObjects()
    private var refreshScheduled = false

    /// Every transcript text view (the find looks through its conversation's).
    private static let views = NSHashTable<ClaudeOutputTextView>.weakObjects()

    static func register(_ view: ClaudeOutputTextView) { views.add(view) }

    private var searching: Bool { shown && !query.isEmpty }

    // MARK: Commands

    /// ⌘F: shows the bar (or, already open, puts the cursor in it).
    func show() {
        if !shown {
            shown = true
            if !query.isEmpty {
                wantsAllRows.send(query)
                DispatchQueue.main.async { self.refresh(select: .nearest) }
            }
        }
        focusToken += 1
    }

    /// Done, or Esc in the field: the highlights go, the cursor goes back
    /// to the composer. The text stays for the next ⌘F, as in Safari.
    func hide() {
        guard shown else { return }
        shown = false
        clearHighlights()
        matches = []
        count = 0
        current = nil
        conversation?.focusComposer()
    }

    func next() { step(1) }
    func previous() { step(-1) }

    /// ⌘E: the selected text becomes what's found.
    func use(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        query = String(t.prefix(200))
        show()
    }

    private func step(_ by: Int) {
        if !shown { show() }
        guard !query.isEmpty else { return }
        if matches.isEmpty { refresh(select: .none) }
        guard !matches.isEmpty else { return }
        if let c = current {
            current = (c + by + matches.count) % matches.count
        } else {
            current = by > 0 ? 0 : matches.count - 1
        }
        drawHighlights()
        reveal(force: true)
    }

    // MARK: Changes

    private func queryChanged() {
        guard shown else { return }
        if query.isEmpty {
            clearHighlights()
            matches = []
            count = 0
            current = nil
            return
        }
        // Once typing pauses, after the rows it asked for are laid out.
        queryGeneration += 1
        let generation = queryGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            guard generation == self.queryGeneration, self.searching else { return }
            self.wantsAllRows.send(self.query)
            DispatchQueue.main.async { self.refresh(select: .nearest) }
        }
    }
    private var queryGeneration = 0

    /// A transcript text view of this conversation appeared or its text
    /// changed (a reply streaming in, a tool opened): find again, at most a
    /// few times a second, keeping the current match.
    func textChanged() {
        guard searching, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.refreshScheduled = false
            if self.searching { self.refresh(select: .keep) }
        }
    }

    // MARK: Finding

    private enum Selection {
        /// The first match from the top of what's on screen (a new search).
        case nearest
        /// The same match as before, if it's still there.
        case keep
        case none
    }

    #if DEBUG
    /// How long the last search took (the debug `find` command).
    private(set) var lastRefreshSeconds: Double = 0
    #endif

    private func refresh(select: Selection) {
        guard searching, let conversation else { return }
        #if DEBUG
        let started = Date()
        defer { lastRefreshSeconds = Date().timeIntervalSince(started) }
        #endif
        let previous = current.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        let views = Self.views.allObjects.filter {
            $0.window != nil && $0.quoteTarget?.conversation === conversation && $0.textStorage?.length ?? 0 > 0
        }
        var found: [(Match, CGPoint)] = []
        for view in views {
            guard let storage = view.textStorage else { continue }
            // In reading order by the view's place, then by place in its
            // text (a table's cells read left to right, row by row).
            let origin = Self.top(of: view.bounds, in: view)
            let string = storage.string as NSString
            var from = 0
            while from < string.length {
                let r = string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                     range: NSRange(location: from, length: string.length - from))
                guard r.location != NSNotFound, r.length > 0 else { break }
                found.append((Match(view: view, range: r), CGPoint(x: CGFloat(r.location), y: origin.y)))
                from = NSMaxRange(r)
            }
        }
        found.sort { $0.1.y != $1.1.y ? $0.1.y < $1.1.y : $0.1.x < $1.1.x }
        matches = found.map(\.0)
        count = matches.count

        switch select {
        case .keep:
            current = previous.flatMap { p in
                matches.firstIndex { $0.view === p.view && $0.range == p.range }
                    ?? matches.firstIndex { $0.view === p.view && $0.range.location >= p.range.location }
            } ?? (matches.isEmpty ? nil : 0)
        case .nearest:
            // The first match from the top of the screen (by its view; a
            // long reply's own matches are measured).
            let top = visibleTop(views.first)
            current = matches.isEmpty ? nil : (matches.indices.first { i in
                guard let view = matches[i].view else { return false }
                return found[i].1.y + (Self.rect(of: matches[i].range, in: view)?.minY ?? 0) >= top
            } ?? matches.count - 1)
        case .none:
            current = nil
        }
        drawHighlights()
        if select == .nearest { reveal(force: false) }
    }

    /// Where a range is drawn in its text view.
    private static func rect(of range: NSRange, in view: NSTextView) -> NSRect? {
        guard let layout = view.layoutManager, let container = view.textContainer else { return nil }
        var rect = layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
        rect.origin.x += view.textContainerOrigin.x
        rect.origin.y += view.textContainerOrigin.y
        return rect
    }

    /// Where a rect in a text view sits in the transcript's document, from
    /// its top (reading order).
    private static func top(of rect: NSRect, in view: NSView) -> CGPoint {
        guard let doc = transcriptScroll(of: view)?.documentView else {
            let r = view.convert(rect, to: nil)
            return CGPoint(x: r.minX, y: -r.maxY)
        }
        let r = view.convert(rect, to: doc)
        return CGPoint(x: r.minX, y: doc.isFlipped ? r.minY : doc.bounds.height - r.maxY)
    }

    /// The transcript's scroll view: the outermost one around the text (a
    /// code block may have its own, sideways).
    private static func transcriptScroll(of view: NSView) -> NSScrollView? {
        var outer: NSScrollView?
        var v = view.superview
        while let s = v {
            if let scroll = s as? NSScrollView { outer = scroll }
            v = s.superview
        }
        return outer
    }

    private func visibleTop(_ view: NSView?) -> CGFloat {
        guard let view, let scroll = Self.transcriptScroll(of: view), let doc = scroll.documentView else { return 0 }
        let visible = scroll.documentVisibleRect
        return (doc.isFlipped ? visible.minY : doc.bounds.height - visible.maxY) + scroll.contentInsets.top
    }

    // MARK: Showing

    /// Every match tinted, the current one in find yellow (as Safari and
    /// Xcode do).
    private func drawHighlights() {
        clearHighlights()
        let others: [NSAttributedString.Key: Any] = [.backgroundColor: Self.otherColor]
        let currentAttributes: [NSAttributedString.Key: Any] = [
            .backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black,
        ]
        for (i, m) in matches.enumerated() {
            guard let view = m.view, let layout = view.layoutManager,
                  NSMaxRange(m.range) <= view.textStorage?.length ?? 0 else { continue }
            layout.addTemporaryAttributes(i == current ? currentAttributes : others, forCharacterRange: m.range)
            highlighted.add(view)
        }
    }

    private func clearHighlights() {
        for view in highlighted.allObjects {
            guard let layout = view.layoutManager, let length = view.textStorage?.length else { continue }
            let all = NSRange(location: 0, length: length)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        }
        highlighted.removeAllObjects()
    }

    private static let otherColor = NSColor(name: nil) { a in
        NSColor.findHighlightColor.withAlphaComponent(a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.3 : 0.4)
    }

    /// Bring the current match into view (centered, unless it's already in
    /// view and `force` is off) and point it out.
    private func reveal(force: Bool) {
        guard let c = current, matches.indices.contains(c), let view = matches[c].view,
              let rect = Self.rect(of: matches[c].range, in: view) else { return }
        let range = matches[c].range
        if let scroll = Self.transcriptScroll(of: view), let doc = scroll.documentView {
            let r = view.convert(rect, to: doc)
            let clip = scroll.contentView
            let insets = scroll.contentInsets
            var visible = clip.bounds
            // What isn't under the tab row's fade or the composer.
            visible.origin.y += doc.isFlipped ? insets.top + 40 : insets.bottom + 40
            visible.size.height -= insets.top + insets.bottom + 80
            if force || !visible.contains(r) {
                willSeek.send()
                let height = clip.bounds.height
                var y = r.midY - height / 2 + (doc.isFlipped ? (insets.bottom - insets.top) / 2 : (insets.top - insets.bottom) / 2)
                if !force, visible.contains(r) { y = clip.bounds.minY }
                y = min(max(y, -(doc.isFlipped ? insets.top : insets.bottom)),
                        doc.bounds.height - height + (doc.isFlipped ? insets.bottom : insets.top))
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
                scroll.reflectScrolledClipView(clip)
            }
        } else {
            view.scrollToVisible(rect.insetBy(dx: 0, dy: -80))
        }
        view.showFindIndicator(for: range)
    }
}

// MARK: - The bar

/// The find bar, floating at the top of the conversation under the tab row.
struct ClaudeFindBar: View {
    @ObservedObject var find: ClaudeFind
    @FocusState private var focused: Bool

    var body: some View {
        if find.shown {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "magnifyingglass")
                    .font(.toasty(Theme.Size.meta, .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, Theme.Space.s)
                TextField("Find in Conversation", text: $find.query)
                    .textFieldStyle(.plain)
                    .font(.toasty(Theme.Size.control))
                    .focused($focused)
                    .onSubmit { find.next() }
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.shift) else { return .ignored }
                        find.previous()
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        find.hide()
                        return .handled
                    }
                if !find.query.isEmpty {
                    Text(status)
                        .font(.toasty(Theme.Size.meta))
                        .monospacedDigit()
                        .foregroundStyle(find.count == 0 ? .tertiary : .secondary)
                        .fixedSize()
                }
                Divider().frame(height: 16).padding(.horizontal, Theme.Space.xxs)
                FindBarButton(symbol: "chevron.up", tooltip: "Previous Match", keys: "⇧⌘G") { find.previous() }
                    .disabled(find.count == 0)
                FindBarButton(symbol: "chevron.down", tooltip: "Next Match", keys: "⌘G") { find.next() }
                    .disabled(find.count == 0)
                FindBarButton(symbol: "xmark", tooltip: "Done", keys: "esc") { find.hide() }
            }
            .padding(Theme.Space.xxs)
            .frame(width: 340, height: 34)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous).fill(Color.claudeField))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.Stroke.border, lineWidth: 0.5))
            .liftShadow()
            // On the next turn: in onAppear the field isn't in the window
            // yet, and the focus request is dropped (⌘F had to be pressed
            // twice).
            .onAppear { DispatchQueue.main.async { focused = true } }
            .onChange(of: find.focusToken) { _, _ in focused = true }
            .transition(.opacity.combined(with: .offset(y: -6)))
        }
    }

    private var status: String {
        guard find.count > 0 else { return "No Matches" }
        guard let c = find.current else { return find.count == 1 ? "1 match" : "\(find.count) matches" }
        return "\(c + 1) of \(find.count)"
    }
}

private struct FindBarButton: View {
    let symbol: String
    let tooltip: String
    let keys: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.toasty(Theme.Size.caption, .semibold))
                .foregroundStyle(hovering && enabled ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                    .fill(hovering && enabled ? Theme.Fill.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .tooltip(tooltip, detail: keys)
        .accessibilityLabel(tooltip)
    }
}
