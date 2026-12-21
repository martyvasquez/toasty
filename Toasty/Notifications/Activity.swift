import AppKit
import Combine
import IOKit.pwr_mgt
import SwiftUI
@preconcurrency import UserNotifications

/// What Claude is doing in each conversation, for everything outside the
/// conversation itself: the sidebar, the dock badge, the sound, the toast,
/// macOS notifications, keep-awake, and close/quit confirmations.
@MainActor
final class Activity: NSObject, ObservableObject {
    static let shared = Activity()

    enum State: String { case idle, working, waiting }

    private struct Entry {
        var state: State
        /// When the current stretch of work began.
        var since: Date
    }

    private struct Message {
        var text: String
        var date: Date
        /// The turn ended with an error rather than finishing.
        var stopped = false
        /// Auto-Send paused here and is waiting for the user.
        var paused = false
    }

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let body: String
        let location: String
        /// Its status color (see `StatusColor`).
        let color: Color
        weak var conversation: ClaudeConversation?
        /// What clicking it does when it isn't about a conversation.
        var action: (() -> Void)?

        static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
    }

    @Published private var entries: [UUID: Entry] = [:]
    @Published private var messages: [UUID: Message] = [:]
    @Published private(set) var toast: Toast?
    private var dismissWork: DispatchWorkItem?
    /// The macOS notifications posted about each conversation, to take
    /// them back once it's seen.
    private var banners: [UUID: [String]] = [:]
    private var cancellables: Set<AnyCancellable> = []

    private override init() {
        super.init()
        // Coming back to Toasty: the conversation on screen has been seen.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { Activity.shared.markShownAsSeen() }
        }
        // Back in the main window from another of Toasty's (Settings, a
        // sheet): the app was active all along, the conversation wasn't seen.
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard AppDelegate.shared.windowController?.window?.isKeyWindow == true else { return }
                Activity.shared.markShownAsSeen()
            }
        }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Call at launch.
    func start() {
        // Another workspace or tab is shown (however that came about: the
        // sidebar, a shortcut, the one before it closing).
        WorkspaceStore.shared.selectionChanged
            .sink { [weak self] in self?.markShownAsSeenIfInFront() }
            .store(in: &cancellables)
        syncDockBadge()
    }

    // MARK: State

    func state(of conversation: ClaudeConversation) -> State {
        entries[conversation.id]?.state ?? .idle
    }

    func setAgentState(_ conversation: ClaudeConversation, _ raw: String) {
        let state = State(rawValue: raw) ?? .idle
        let now = Date()
        switch state {
        case .idle:
            entries[conversation.id] = nil
        case .working:
            let since = entries[conversation.id].flatMap { $0.state == .working ? $0.since : nil } ?? now
            entries[conversation.id] = Entry(state: .working, since: since)
        case .waiting:
            entries[conversation.id] = Entry(state: .waiting, since: now)
        }
        stateDidChange()
    }

    /// When the earliest working conversation of these started, if any.
    func workingSince(_ conversations: [ClaudeConversation]) -> Date? {
        conversations.compactMap { c in entries[c.id].flatMap { $0.state == .working ? $0.since : nil } }.min()
    }

    /// The latest message (needs you / finished) from any of these.
    /// The conversation's last turn ended with an error (shown red).
    func isStopped(_ c: ClaudeConversation) -> Bool { messages[c.id]?.stopped == true }

    func latestMessage(_ conversations: [ClaudeConversation]) -> String? {
        conversations.compactMap { messages[$0.id] }.max { $0.date < $1.date }?.text
    }

    func forget(_ conversation: ClaudeConversation) {
        entries[conversation.id] = nil
        messages[conversation.id] = nil
        retract(conversation)
        stateDidChange()
    }

    private var allConversations: [ClaudeConversation] {
        WorkspaceStore.shared.workspaces.flatMap(\.conversations)
    }

    private func stateDidChange() {
        syncDockBadge()
        syncPowerAssertion()
    }

    // MARK: Attention

    /// The conversation is on screen: its tab is selected in the shown
    /// workspace, and Toasty's window is key.
    func isVisible(_ conversation: ClaudeConversation) -> Bool {
        guard NSApp.isActive, AppDelegate.shared.windowController?.window?.isKeyWindow == true else { return false }
        return isShown(conversation)
    }

    /// Its tab is selected in the shown workspace.
    private func isShown(_ conversation: ClaudeConversation) -> Bool {
        guard let w = conversation.workspace else { return false }
        return w.store?.activeID == w.id && w.selectedID == conversation.id
    }

    func markShownAsSeen() {
        if let c = WorkspaceStore.shared.active?.selected, c.attention { c.attention = false }
        syncDockBadge()
    }

    /// For changes that can happen while the user is elsewhere (a tab
    /// renamed by Claude counts as a selection change): seen only if
    /// Toasty's window is the one in front of them.
    private func markShownAsSeenIfInFront() {
        var inFront = NSApp.isActive && AppDelegate.shared.windowController?.window?.isKeyWindow == true
        #if DEBUG
        // Tests run while another app is frontmost.
        if ActivityToastView.alwaysShow { inFront = true }
        #endif
        if inFront { markShownAsSeen() }
    }

    func attentionChanged(_ conversation: ClaudeConversation) {
        if !conversation.attention { retract(conversation) }
        syncDockBadge()
    }

    /// The conversation has been seen (or is gone): what was put up about
    /// it comes down, the toast in the window and the banners in
    /// Notification Center.
    private func retract(_ conversation: ClaudeConversation) {
        if toast?.conversation === conversation { dismissToast() }
        if let ids = banners.removeValue(forKey: conversation.id) {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Jump to the latest conversation needing the user: waiting first,
    /// then finished unseen (⌃⌘U).
    func jumpToLatest() {
        let all = allConversations
        let waiting = all.filter { !$0.requests.isEmpty }
        let unseen = all.filter(\.attention)
        func latest(_ list: [ClaudeConversation]) -> ClaudeConversation? {
            list.max { (messages[$0.id]?.date ?? .distantPast) < (messages[$1.id]?.date ?? .distantPast) }
        }
        guard let target = latest(waiting) ?? latest(unseen) else { NSSound.beep(); return }
        show(target)
    }

    func show(_ conversation: ClaudeConversation) {
        guard let w = conversation.workspace, let store = w.store else { return }
        store.activate(w.id)
        w.select(conversation)
        AppDelegate.shared.windowController?.showWindow(nil)
        conversation.focusComposer()
    }

    // MARK: Notifications

    /// Something happened in a conversation the user should know about
    /// (finished, stopped, needs them): sound, attention, toast, banner.
    func present(source conversation: ClaudeConversation, title: String, body rawBody: String,
                 stopped: Bool = false, paused: Bool = false) {
        // One line of text for the sidebar, toast and banner.
        let body = rawBody.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " ")
        messages[conversation.id] = Message(text: body.isEmpty ? title : body, date: Date(), stopped: stopped, paused: paused)

        // 1. Sound (Settings ▸ General).
        AlertSound.shared.playIfEnabled()

        let visible = isVisible(conversation)

        // 2. Attention, unless the user is looking right at it.
        if !visible {
            conversation.attention = true
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
        syncDockBadge()

        let location = [conversation.workspace?.displayName, conversation.title]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " › ")

        // 3. In-window toast (not for the conversation on screen).
        if !visible {
            let color = !conversation.requests.isEmpty || paused ? StatusColor.needsInput
                : stopped ? StatusColor.stopped : StatusColor.ready
            present(Toast(title: title, body: body, location: location, color: color, conversation: conversation))
        }

        // 4. A macOS notification when Toasty isn't frontmost.
        if !NSApp.isActive {
            postSystemNotification(conversation, title: title, body: body, location: location)
        }
    }

    /// Something about Toasty itself the user should know (a setting that
    /// changed by itself): a toast, and a macOS notification when Toasty
    /// isn't frontmost. Clicking the toast runs `action`.
    func announce(title: String, body: String, action: (() -> Void)? = nil) {
        present(Toast(title: title, body: body, location: "", color: StatusColor.needsInput, action: action),
                seconds: 10)
        if !NSApp.isActive { postSystemNotification(nil, title: title, body: body, location: "") }
    }

    private func present(_ toast: Toast, seconds: Double = 6) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { self.toast = toast }
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard self?.toast?.id == toast.id else { return }
            withAnimation(.easeOut(duration: 0.25)) { self?.toast = nil }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func dismissToast() {
        withAnimation(.easeOut(duration: 0.2)) { toast = nil }
    }

    func open(_ toast: Toast) {
        dismissToast()
        if let c = toast.conversation { show(c) } else { toast.action?() }
    }

    private func postSystemNotification(_ c: ClaudeConversation?, title: String, body: String, location: String) {
        let id = c?.id.uuidString
        let requestID = UUID().uuidString
        if let c { banners[c.id, default: []].append(requestID) }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = title
            content.subtitle = location
            content.body = String(body.prefix(300))
            if let id {
                content.userInfo = ["conversation": id]
                content.threadIdentifier = id
            }
            // Toasty plays its own sound.
            let request = UNNotificationRequest(identifier: requestID, content: content, trigger: nil)
            center.add(request)
        }
    }

    // MARK: Notifications (sidebar)

    /// A conversation that needs the user, for the sidebar's list. Derived
    /// from live state, so it goes away by itself once answered or seen.
    struct Notice: Identifiable {
        enum Kind { case permission, question, plan, paused, stopped, finished }
        let conversation: ClaudeConversation
        let kind: Kind
        let text: String
        let date: Date
        var id: UUID { conversation.id }
    }

    /// Waiting conversations first, then stopped and finished ones; newest
    /// first within each. The same set the dock badge counts.
    var notices: [Notice] {
        let list: [Notice] = allConversations.compactMap { c in
            let date = messages[c.id]?.date ?? entries[c.id]?.since ?? .distantPast
            if let r = c.requests.first {
                let kind: Notice.Kind = switch r.toolName {
                case "AskUserQuestion": .question
                case "ExitPlanMode": .plan
                default: .permission
                }
                // A plan's summary only repeats the row's title.
                return Notice(conversation: c, kind: kind, text: kind == .plan ? "" : r.summary, date: date)
            }
            guard c.attention else { return nil }
            let m = messages[c.id]
            return Notice(conversation: c, kind: m?.paused == true ? .paused : m?.stopped == true ? .stopped : .finished,
                          text: m?.text ?? "", date: date)
        }
        func rank(_ k: Notice.Kind) -> Int { k == .finished ? 2 : (k == .stopped ? 1 : 0) }
        return list.sorted { (rank($0.kind), $1.date) < (rank($1.kind), $0.date) }
    }

    /// A line in the bell's list: a conversation's state, while it's not
    /// the one on screen. Derived from live state, so it goes away once
    /// you look at the tab (or answer it).
    struct BellEntry: Identifiable {
        /// In the list's order: what you'd look at first.
        enum Kind: Int, CaseIterable { case working, needsYou, failed, done }
        let conversation: ClaudeConversation
        let kind: Kind
        let title: String
        let text: String
        let date: Date
        var id: UUID { conversation.id }
    }

    /// The bell's list is open (⇧⌘N, or its button).
    @Published var bellOpen = false

    /// ⌘n while the bell's list is open: go to its nth line.
    @discardableResult
    func openBellEntry(_ n: Int) -> Bool {
        let list = bellEntries
        guard list.indices.contains(n - 1) else { return false }
        bellOpen = false
        show(list[n - 1].conversation)
        return true
    }

    /// Everything going on away from the tab you're on: by kind (in
    /// progress, needs you, failed, done), newest first within each. ⌘1–9
    /// go to them in this order while the list is open.
    var bellEntries: [BellEntry] {
        let noticed = Dictionary(notices.map { ($0.conversation.id, $0) }, uniquingKeysWith: { a, _ in a })
        return allConversations.compactMap { c -> BellEntry? in
            guard !isShown(c) else { return nil }
            if let n = noticed[c.id] {
                let (kind, title): (BellEntry.Kind, String) = switch n.kind {
                case .permission: (.needsYou, "Needs permission")
                case .question: (.needsYou, "Has a question")
                case .plan: (.needsYou, "Plan ready for review")
                case .paused: (.needsYou, "Paused")
                case .stopped: (.failed, "Failed")
                case .finished: (.done, "Done")
                }
                return BellEntry(conversation: c, kind: kind, title: title, text: n.text, date: n.date)
            }
            if let e = entries[c.id], e.state == .working {
                return BellEntry(conversation: c, kind: .working, title: "Working", text: "", date: e.since)
            }
            return nil
        }
        .sorted { ($0.kind.rawValue, $1.date) < ($1.kind.rawValue, $0.date) }
    }

    /// Workspaces with something for you (waiting on you, or finished
    /// unseen), in the sidebar's order: ⌘1–⌘9 go to them, and their rows
    /// show the number.
    var numberedWorkspaces: [Workspace] {
        let ids = Set(notices.compactMap { $0.conversation.workspace?.id })
        return WorkspaceStore.shared.workspaces.filter { ids.contains($0.id) }
    }

    /// A workspace's ⌘-number, if it has one (1–9).
    func number(for workspace: Workspace) -> Int? {
        numberedWorkspaces.firstIndex { $0.id == workspace.id }.map { $0 + 1 }.flatMap { $0 <= 9 ? $0 : nil }
    }

    /// ⌘n: the nth numbered workspace's most pressing tab (a question or
    /// permission before a finished one; the newest within each).
    @discardableResult
    func showNumbered(_ n: Int) -> Bool {
        let list = numberedWorkspaces
        guard list.indices.contains(n - 1) else { return false }
        let w = list[n - 1]
        guard let notice = notices.first(where: { $0.conversation.workspace?.id == w.id }) else { return false }
        show(notice.conversation)
        return true
    }

    // MARK: Dock badge

    /// Conversations needing the user: waiting on them, or finished unseen.
    var needingCount: Int {
        allConversations.filter { !$0.requests.isEmpty || $0.attention }.count
    }

    private var badgeAuthorized = false
    private var askedForBadge = false

    /// Bumped whenever what needs the user may have changed, so the bell
    /// (which reads conversations' state) redraws.
    @Published private(set) var revision = 0

    func syncDockBadge() {
        revision &+= 1
        let n = needingCount
        let label = n > 0 ? (n > 99 ? "99+" : String(n)) : nil
        guard NSApp.dockTile.badgeLabel != label else { return }
        if label != nil, !badgeAuthorized, !askedForBadge {
            // Badges need notification permission on current macOS.
            askedForBadge = true
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        Activity.shared.badgeAuthorized = granted
                        Activity.shared.syncDockBadge()
                    }
                }
            }
        }
        NSApp.dockTile.badgeLabel = label
        NSApp.dockTile.display()
    }

    // MARK: Keep awake

    private var powerAssertion: IOPMAssertionID = 0

    /// While any conversation is working, prevent idle system sleep (the
    /// display may still sleep).
    private func syncPowerAssertion() {
        let anyWorking = entries.values.contains { $0.state == .working }
        if anyWorking && powerAssertion == 0 {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Claude Code is working in Toasty" as CFString, &id)
            if result == kIOReturnSuccess { powerAssertion = id }
        } else if !anyWorking && powerAssertion != 0 {
            IOPMAssertionRelease(powerAssertion)
            powerAssertion = 0
        }
    }

    var keepingAwake: Bool { powerAssertion != 0 }

    // MARK: Confirmations

    /// Why closing these would interrupt something, or nil if it wouldn't.
    func closeWarning(conversations: [ClaudeConversation], terminals: [TerminalSession], action: String) -> String? {
        let working = conversations.filter { $0.phase != .idle && $0.requests.isEmpty }.count
        let waiting = conversations.filter { !$0.requests.isEmpty }.count
        let running = terminals.compactMap { $0.hasRunningProcess ? $0.terminalView?.pty?.foregroundName ?? "a program" : nil }
        var parts: [String] = []
        func tabs(_ n: Int) -> String { n == 1 ? "1 conversation" : "\(n) conversations" }
        if working > 0 { parts.append("Claude is working in \(tabs(working))") }
        if waiting > 0 { parts.append("Claude is waiting for you in \(tabs(waiting))") }
        if !running.isEmpty {
            let names = Array(Set(running)).sorted().map { "“\($0)”" }.joined(separator: ", ")
            parts.append(running.count == 1 ? "\(names) is running in a terminal" : "\(names) are running in \(running.count) terminals")
        }
        guard !parts.isEmpty else { return nil }
        let lead = parts.joined(separator: "; ")
        return "\(lead.prefix(1).uppercased() + lead.dropFirst()). If you \(action), it will be stopped."
    }

    /// Ask before closing; `proceed` runs if there's nothing to lose or the
    /// user confirms.
    func confirm(_ message: String?, title: String, button: String,
                 cancel: (() -> Void)? = nil, proceed: @escaping () -> Void) {
        guard let message else { proceed(); return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        if let window = AppDelegate.shared.windowController?.window, window.isVisible {
            alert.beginSheetModal(for: window) { $0 == .alertFirstButtonReturn ? proceed() : cancel?() }
        } else if alert.runModal() == .alertFirstButtonReturn {
            proceed()
        } else {
            cancel?()
        }
    }

    // MARK: Transcripts

    /// Claude Code's saved transcript for a session:
    /// `~/.claude/projects/<project>/<session>.jsonl`.
    nonisolated static func transcriptURL(for id: String) -> URL? {
        let fm = FileManager.default
        let configDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            .map { URL(fileURLWithPath: $0) }
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let projects = configDir.appendingPathComponent("projects")
        guard let dirs = try? fm.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else { return nil }
        return dirs
            .map { $0.appendingPathComponent("\(id).jsonl") }
            .first { fm.fileExists(atPath: $0.path) }
    }
}

extension Activity: UNUserNotificationCenterDelegate {
    /// Clicking a banner jumps to its conversation.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["conversation"] as? String
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NSApp.activate()
                if let id, let uuid = UUID(uuidString: id),
                   let c = WorkspaceStore.shared.workspaces.flatMap(\.conversations).first(where: { $0.id == uuid }) {
                    Activity.shared.show(c)
                }
            }
        }
        completionHandler()
    }

    /// Toasty is frontmost: its own toast is enough.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}

/// The toast overlay at the window's top-right, below the tab row.
struct ActivityToastView: View {
    @ObservedObject var activity: Activity = .shared
    @Environment(\.controlActiveState) private var activeState

    #if DEBUG
    /// Debug: show the toast even when the window isn't key (tests run
    /// while another app is frontmost).
    nonisolated(unsafe) static var alwaysShow = false
    #endif

    private var windowIsKey: Bool {
        #if DEBUG
        if Self.alwaysShow { return true }
        #endif
        return activeState == .key
    }

    var body: some View {
        if windowIsKey, let toast = activity.toast {
            HStack(alignment: .top, spacing: 10) {
                StatusDot(color: toast.color)
                    .frame(height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(toast.title)
                        .font(.toasty(Theme.Size.meta, .semibold))
                    if !toast.body.isEmpty {
                        Text(toast.body)
                            .font(.toasty(Theme.Size.meta))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if !toast.location.isEmpty {
                        Text(toast.location)
                            .font(.toasty(Theme.Size.caption))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Button { activity.dismissToast() } label: {
                    Image(systemName: "xmark")
                        .font(.toasty(Theme.Glyph.small, .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 300, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(toast.color.opacity(0.45), lineWidth: 1))
            .popoverShadow()
            .contentShape(Rectangle())
            .onTapGesture { activity.open(toast) }
            .padding(12)
            .transition(.move(edge: .top).combined(with: .opacity))
            .id(toast.id)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
        }
    }
}

/// The app's status colors, the same in sidebar rows, tabs and
/// notifications. Color only where you're needed: orange = Claude needs
/// your input, red = stopped with an error. Finished (ready to review) is a
/// quiet gray dot; idle and working are gray too (icons, a spinner). Blue is
/// kept for structure (headings), and selection is a background.
/// A conversation's status, by color: needs you (orange), finished and
/// not yet seen (blue), stopped on a problem (red). Working is a spinner.
enum StatusColor {
    static let needsInput = fixed(.systemOrange)
    static let ready = fixed(.systemBlue)
    static let stopped = fixed(.systemRed)

    /// A system color at its standard light or dark value wherever it's
    /// drawn. The sidebar has a vibrant appearance, under which the system
    /// colors come out lighter (its orange was yellower than a tab's): a
    /// status is one color everywhere.
    private static func fixed(_ color: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
                .map { $0 == .darkAqua || $0 == .vibrantDark } ?? false
            var resolved = color
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB) ?? color
            }
            return resolved
        })
    }
}

/// A status dot (see `StatusColor`): one size wherever a status shows (the
/// sidebar, the tabs, the inspector). With `pulses` (a status waiting on
/// you: needs you, or a problem), a ring of its color grows out of it and
/// fades for its first minute, announcing that it's new; then it sits
/// still in its color. Every pulse is on one beat (its phase comes from the
/// clock, not from when the dot appeared). Not with Reduce Motion.
struct StatusDot: View {
    let color: Color
    var pulses = false
    @State private var announcing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size: CGFloat = 6
    /// One pulse, and how long a new status keeps pulsing.
    static let period: TimeInterval = 1.6
    static let announces: TimeInterval = 60

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: Self.size, height: Self.size)
            .background {
                if pulses, announcing, !reduceMotion {
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let phase = t.truncatingRemainder(dividingBy: Self.period) / Self.period
                        // Quick out of the dot, slowing as it fades.
                        let eased = 1 - (1 - phase) * (1 - phase)
                        Circle()
                            .stroke(color, lineWidth: 1.5)
                            .scaleEffect(1 + 1.6 * eased)
                            .opacity(0.7 * (1 - eased))
                    }
                    .transition(.opacity)
                }
            }
            .task(id: pulses) {
                guard pulses else { announcing = false; return }
                announcing = true
                try? await Task.sleep(for: .seconds(Self.announces))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.6)) { announcing = false } }
            }
    }
}
