import SwiftUI

/// The bell in the titlebar: what's going on in the tabs you're not
/// looking at, grouped (in progress, needs you, failed, done) and newest
/// first within each, so it's clear where to go back to. Each line goes
/// away once you look at its tab. The bell counts what's waiting, in the
/// most pressing status's color. ⌃⌘N opens and closes it; while it's
/// open, ⌘1–9 go straight to a line.
struct NotificationBell: View {
    @ObservedObject private var activity = Activity.shared

    var body: some View {
        let _ = activity.revision
        let entries = activity.bellEntries
        let waiting = entries.filter { $0.kind != .working }
        BarIconButton(symbol: "bell",
                      tooltip: Tooltip(title: "Notifications", shortcut: "⌃⌘N",
                                       detail: "What's going on in your other tabs."),
                      active: activity.bellOpen,
                      size: CGSize(width: 28, height: TabStyle.height)) {
            activity.bellOpen.toggle()
        }
        .overlay(alignment: .topTrailing) {
            if let color = Self.color(waiting) {
                Text("\(waiting.count)")
                    .font(.toasty(9, .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 3.5)
                    .frame(minWidth: 14, minHeight: 14)
                    .background(Capsule().fill(color))
                    .offset(x: 2, y: -1)
                    .allowsHitTesting(false)
            }
        }
        .popover(isPresented: $activity.bellOpen, arrowEdge: .bottom) {
            NotificationList(entries: entries) { open($0) }
        }
    }

    // ⌘1–9 while it's open: the Workspace menu's numbered items ask
    // `Activity.openBellEntry`. Esc closes it, as any popover.
    private func open(_ entry: Activity.BellEntry) {
        activity.bellOpen = false
        activity.show(entry.conversation)
    }

    /// Needs you before failed before done.
    private static func color(_ entries: [Activity.BellEntry]) -> Color? {
        if entries.contains(where: { $0.kind == .needsYou }) { return StatusColor.needsInput }
        if entries.contains(where: { $0.kind == .failed }) { return StatusColor.stopped }
        if entries.contains(where: { $0.kind == .done }) { return StatusColor.ready }
        return nil
    }
}

private struct NotificationList: View {
    let entries: [Activity.BellEntry]
    let onOpen: (Activity.BellEntry) -> Void

    private static func title(_ kind: Activity.BellEntry.Kind) -> String {
        switch kind {
        case .working: "In Progress"
        case .needsYou: "Needs You"
        case .failed: "Failed"
        case .done: "Done"
        }
    }

    var body: some View {
        Group {
            if entries.isEmpty {
                Text("Nothing new in your other tabs.")
                    .font(.toasty(Theme.Size.meta))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Space.l)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        let kinds = Activity.BellEntry.Kind.allCases.filter { k in entries.contains { $0.kind == k } }
                        ForEach(kinds, id: \.self) { kind in
                            // A menu's section header: its text sits low,
                            // close to its rows and apart from the ones above.
                            Text(Self.title(kind))
                                .font(.toasty(Theme.Size.caption, .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, Theme.Menu.rowPadding)
                                .padding(.bottom, Theme.Space.xxs)
                                .frame(height: kind == kinds.first ? Theme.Menu.headerHeight - Theme.Space.xs : Theme.Menu.headerHeight,
                                       alignment: .bottom)
                            ForEach(entries.filter { $0.kind == kind }) { entry in
                                let n = (entries.firstIndex { $0.id == entry.id } ?? 99) + 1
                                NotificationRow(entry: entry, number: n <= 9 ? n : nil) { onOpen(entry) }
                            }
                        }
                    }
                    .padding(Theme.Menu.inset)
                    .padding(.bottom, Theme.Space.xxs)
                }
                .frame(maxHeight: 480)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 440)
    }
}

/// One line: its status, workspace › tab, what Claude said (as much as
/// fits), how long ago, and its ⌘ number.
private struct NotificationRow: View {
    let entry: Activity.BellEntry
    let number: Int?
    let action: () -> Void
    @State private var hovering = false

    /// One line: shorter than a menu's row, as the list can be long.
    static let height: CGFloat = 28

    private var location: String {
        [entry.conversation.workspace?.displayName, entry.conversation.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")
    }

    /// What Claude said. The section header names the status; under Needs
    /// You, what it needs (a question, a permission) leads.
    private var detail: String {
        guard entry.kind == .needsYou else { return entry.text }
        return entry.text.isEmpty ? entry.title : "\(entry.title) · \(entry.text)"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.s + Theme.Space.xxs) {
                mark.frame(width: StatusDot.size + Theme.Space.xxs)
                (Text(location).foregroundStyle(.primary).fontWeight(.medium)
                    + Text(detail.isEmpty ? "" : "  " + detail).foregroundStyle(.secondary))
                    .font(.toasty(Theme.Size.control))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: Theme.Space.m)
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text(Self.ago(entry.date))
                        .font(.toasty(Theme.Size.caption).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(number.map { "⌘\($0)" } ?? "")
                    .font(.toasty(Theme.Size.caption).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 24, alignment: .trailing)
            }
            .padding(.horizontal, Theme.Menu.rowPadding)
            .frame(height: Self.height)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                .fill(hovering ? Theme.Fill.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(detail.isEmpty ? location : "\(location)\n\(detail)")
    }

    @ViewBuilder private var mark: some View {
        switch entry.kind {
        case .working: ProgressView().controlSize(.small).scaleEffect(0.45).frame(height: 8)
        case .needsYou: StatusDot(color: StatusColor.needsInput)
        case .failed: StatusDot(color: StatusColor.stopped)
        case .done: StatusDot(color: StatusColor.ready)
        }
    }

    static func ago(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60)m" }
        if s < 86400 { return "\(s / 3600)h" }
        return "\(s / 86400)d"
    }
}
