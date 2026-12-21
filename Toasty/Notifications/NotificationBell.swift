import SwiftUI

/// The bell in the titlebar: what's going on in the tabs you're not
/// looking at (done, working, failed, needs you), newest first, so it's
/// clear where to go back to. Each line goes away once you look at its
/// tab. A dot on the bell, in the most pressing status's color, says
/// something is waiting.
struct NotificationBell: View {
    @ObservedObject private var activity = Activity.shared
    @State private var open = false

    var body: some View {
        let _ = activity.revision
        let entries = activity.bellEntries
        let waiting = entries.filter { $0.kind != .working }
        BarIconButton(symbol: "bell",
                      tooltip: Tooltip(title: "Notifications",
                                       detail: "What's going on in your other tabs, newest first."),
                      active: open,
                      size: CGSize(width: 28, height: TabStyle.height)) {
            open.toggle()
        }
        .overlay(alignment: .topTrailing) {
            if let color = Self.dotColor(waiting) {
                StatusDot(color: color).offset(x: -6, y: 6).allowsHitTesting(false)
            }
        }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            NotificationList(entries: entries) { entry in
                open = false
                activity.show(entry.conversation)
            }
        }
    }

    /// Needs you before failed before done.
    private static func dotColor(_ entries: [Activity.BellEntry]) -> Color? {
        if entries.contains(where: { $0.kind == .needsYou }) { return StatusColor.needsInput }
        if entries.contains(where: { $0.kind == .failed }) { return StatusColor.stopped }
        if entries.contains(where: { $0.kind == .done }) { return StatusColor.ready }
        return nil
    }
}

private struct NotificationList: View {
    let entries: [Activity.BellEntry]
    let onOpen: (Activity.BellEntry) -> Void

    var body: some View {
        Group {
            if entries.isEmpty {
                VStack(spacing: Theme.Space.xs) {
                    Image(systemName: "bell")
                        .font(.toasty(Theme.Glyph.hero, .light))
                        .foregroundStyle(.tertiary)
                    Text("Nothing new")
                        .font(.toasty(Theme.Size.control, .medium))
                        .foregroundStyle(.secondary)
                    Text("Tabs that finish, fail or need you show here.")
                        .font(.toasty(Theme.Size.meta))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.xxl)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(entries) { entry in
                            NotificationRow(entry: entry) { onOpen(entry) }
                        }
                    }
                    .padding(Theme.Space.xs + Theme.Space.xxs)
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 340)
    }
}

private struct NotificationRow: View {
    let entry: Activity.BellEntry
    let action: () -> Void
    @State private var hovering = false

    private var location: String {
        [entry.conversation.workspace?.displayName, entry.conversation.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s + Theme.Space.xxs) {
                mark.frame(width: 12)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(location)
                            .font(.toasty(Theme.Size.control, .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: Theme.Space.s)
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            Text(Self.ago(entry.date))
                                .font(.toasty(Theme.Size.caption).monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Text(entry.text.isEmpty ? entry.title : "\(entry.title) · \(entry.text)")
                        .font(.toasty(Theme.Size.meta))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                .fill(hovering ? Theme.Fill.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var mark: some View {
        switch entry.kind {
        case .working: ProgressView().controlSize(.small).scaleEffect(0.5).frame(height: 8)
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
