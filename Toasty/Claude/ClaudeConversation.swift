import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// One item in a conversation's transcript.
@MainActor
final class ClaudeItem: ObservableObject, Identifiable {
    enum Kind: Equatable {
        case user
        case assistant
        case thinking
        case tool
        case notice
        /// Claude Code's own warning (an informational message at level
        /// `warning`, e.g. a settings file that isn't in effect).
        case warning
        case error
        /// A message from another Claude Code session (cross-session
        /// messaging); `text` is its body, `sender` the session's name.
        case peer
    }

    let id: String
    let kind: Kind
    /// Markdown (assistant, thinking, notice) or plain text (user, error).
    @Published var text: String
    /// Images attached to a user prompt.
    var images: [NSImage] = []
    /// Other files attached to a user prompt (PDFs, documents…).
    var files: [URL] = []
    /// The session that sent a `.peer` message (its name, as Claude Code
    /// addresses it).
    var sender: String?
    /// When the item was written (from the transcript for resumed sessions).
    var date: Date?
    /// The last reply of a turn: it shows the turn's actions (copy, time).
    @Published var endsTurn = false
    /// When the turn finished, if known.
    var finishedAt: Date?
    /// How long the turn took, when it ran in this app.
    var turnDuration: Int?
    /// The turn's whole response (its replies' text), for Copy.
    var turnText = ""

    /// The API message this came from, while it is streaming.
    var messageID: String?
    /// The id of Claude Code's transcript entry for this reply (what a
    /// fork is cut at).
    var entryUUID: String?
    /// False while text is still streaming in.
    @Published var finalized: Bool
    /// A prompt sent while Claude was working that Claude Code hasn't
    /// picked up yet (drawn as a dashed outline until it does).
    @Published var queued = false

    // Tool calls
    var toolName: String = ""
    @Published var input: [String: Any] = [:]
    @Published var result: String?
    @Published var resultIsError = false
    /// Structured result from Claude Code (e.g. an Edit's patch), if any.
    var toolUseResult: Any?
    @Published var elapsed: Double?
    /// When the call began, if it ran in this app (the Activity tab's clock).
    var started: Date?
    /// Tool calls made by a subagent this tool started (Task / Agent).
    @Published var children: [ClaudeItem] = []

    init(id: String = UUID().uuidString, kind: Kind, text: String = "", finalized: Bool = true) {
        self.id = id
        self.kind = kind
        self.text = text
        self.finalized = finalized
    }

    /// A prompt, or a message from another session: what a turn answers.
    var startsTurn: Bool { kind == .user || kind == .peer }

    static func tool(id: String, name: String, input: [String: Any], finalized: Bool) -> ClaudeItem {
        let item = ClaudeItem(id: id, kind: .tool, finalized: finalized)
        item.toolName = name
        item.input = input
        return item
    }
}

/// The running turn's live numbers for the status line (like the CLI's
/// "✻ Thinking… (23s · ↓ 1.4k tokens)"). Its own object, so a token
/// update redraws the status line, not the transcript.
@MainActor
final class ClaudeTurnActivity: ObservableObject {
    enum Step: Equatable { case working, thinking, writing }

    @Published private(set) var step: Step = .working {
        didSet { if step != oldValue { stepStarted = Date() } }
    }
    /// When `step` last changed (the Activity widget's "Thinking 0:42").
    /// Read on a timer, like `lastHeard`.
    private(set) var stepStarted = Date()
    /// Output tokens this turn: the API's counts for finished messages,
    /// plus an estimate (characters / 4) for the one streaming now.
    @Published private(set) var outputTokens = 0

    /// When Claude Code last sent anything (a streamed word, a running
    /// tool's heartbeat, a request). Read on a timer by the Activity tab,
    /// so it isn't published: it changes many times a second.
    private(set) var lastHeard: Date?
    /// The seconds (since 1970) in which Claude Code was heard, the last
    /// few minutes, ascending: the Activity widget's heartbeat. At most
    /// one entry a second, so it costs next to nothing.
    private(set) var heardSeconds: [Int] = []
    static let heartbeatSeconds = 120

    func heard() {
        let now = Date()
        lastHeard = now
        let s = Int(now.timeIntervalSince1970)
        guard heardSeconds.last != s else { return }
        heardSeconds.append(s)
        if heardSeconds.count > Self.heartbeatSeconds * 2 { heardSeconds.removeFirst(heardSeconds.count - Self.heartbeatSeconds) }
    }

    #if DEBUG
    func debugSetLastHeard(_ date: Date?) { lastHeard = date }
    /// A made-up heartbeat: heard in most of the last two minutes, with
    /// gaps, and `quiet` seconds of nothing at the end.
    func debugFillHeartbeat(quiet: Int = 0) {
        let now = Int(Date().timeIntervalSince1970)
        // Mostly heard, a scatter of missed seconds, and a few longer
        // pauses (a slow tool step).
        let last = now - quiet
        heardSeconds = (min(last, now - Self.heartbeatSeconds)...last).filter { s in
            let h = (s &* 2_654_435_761) & 0xFFFF
            return h % 100 > 18 && (s / 9) % 5 != 2
        }
        lastHeard = heardSeconds.last.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
    #endif

    private var finishedTokens = 0
    private var streamedChars = 0
    private var messageTokens: Int?

    func reset() {
        finishedTokens = 0
        streamedChars = 0
        messageTokens = nil
        step = .working
        publish()
    }

    func messageStarted() {
        finishedTokens += messageTokens ?? streamedChars / 4
        streamedChars = 0
        messageTokens = nil
        step = .working
        publish()
    }

    func blockStarted(_ type: String) {
        let s: Step = type == "thinking" ? .thinking : type == "text" ? .writing : .working
        if step != s { step = s }
    }

    func streamed(_ count: Int) {
        streamedChars += count
        // Publish in steps of a few tokens, not on every delta.
        let estimate = finishedTokens + (messageTokens ?? streamedChars / 4)
        if estimate - outputTokens >= 8 { outputTokens = estimate }
    }

    /// The API's own count for the streaming message (message_delta).
    func messageUsage(_ tokens: Int) {
        messageTokens = tokens
        publish()
    }

    /// The message's blocks are done; a tool may run next.
    func messageStopped() {
        if step != .working { step = .working }
    }

    private func publish() {
        let total = finishedTokens + (messageTokens ?? streamedChars / 4)
        if total != outputTokens { outputTokens = total }
    }
}

/// A permission prompt (or question) Claude Code is waiting on. It
/// came through the SDK's `canUseTool` callback, exactly where the CLI would
/// have shown its own prompt.
struct ClaudePermissionRequest: Identifiable {
    let id: String
    let toolName: String
    let input: [String: Any]
    let toolUseID: String?
    /// Permission rule updates Claude Code suggests ("don't ask again …").
    let suggestions: [[String: Any]]
    let decisionReason: String?
    let blockedPath: String?
    let title: String?
    let description: String?
    /// When it came in (how long Claude has been waiting on you).
    var received = Date()
}

extension ClaudePermissionRequest {
    /// One line saying what Claude is waiting on (toast, banner, sidebar).
    var summary: String {
        switch toolName {
        case "AskUserQuestion": return (input["questions"] as? [[String: Any]])?.first?["question"] as? String ?? "Claude has a question"
        case "ExitPlanMode": return "Claude has a plan ready for review"
        default: return title ?? "Claude needs your permission to use \(ClaudeToolInfo.displayName(toolName))"
        }
    }
}

/// A Claude Code conversation (one tab): the transcript, the agent
/// process, and pending prompts. It renders what Claude Code reports and
/// forwards what the user types or decides; it never steers the agent.
@MainActor
final class ClaudeConversation: ObservableObject, Identifiable {
    let id: UUID
    weak var workspace: Workspace?

    /// Something finished or needs the user while they weren't looking at
    /// this tab (a dot on the tab; cleared when it's shown).
    @Published var attention = false {
        didSet { if attention != oldValue { Activity.shared.attentionChanged(self) } }
    }

    var isSelected: Bool { workspace?.selected === self }

    /// Find in the conversation (⌘F).
    lazy var find: ClaudeFind = {
        let f = ClaudeFind()
        f.conversation = self
        return f
    }()

    /// A name the user gave the tab, if any. It also becomes the session's
    /// name in Claude Code (what other sessions call it).
    @Published var customTitle: String? {
        didSet {
            guard customTitle != oldValue else { return }
            stateDidChange()
            if let name = customTitle.flatMap({ $0.isEmpty ? nil : $0 }) ?? claudeTitle { applyName(name) }
        }
    }

    /// The session's name in Claude Code: the title Claude Code wrote for
    /// the conversation (applied as its name once, so it stays put), or a
    /// name given with /rename or by a fork.
    @Published private(set) var claudeTitle: String?

    /// The tab's title: the user's name for it, else the session's name in
    /// Claude Code, else the conversation's first prompt.
    var title: String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let claudeTitle, !claudeTitle.isEmpty { return claudeTitle }
        guard let first = items.first(where: { $0.kind == .user })?.text else { return "New Chat" }
        let line = first.split(separator: "\n").first.map(String.init) ?? first
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count > 40 ? String(t.prefix(39)) + "…" : t
    }

    enum Phase: Equatable {
        /// No turn running (the agent may or may not be started yet).
        case idle
        /// The agent process is starting.
        case starting
        /// Claude is working on a turn.
        case working
    }

    @Published private(set) var items: [ClaudeItem] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var requests: [ClaudePermissionRequest] = []
    @Published private(set) var sessionID: String?
    @Published private(set) var model: String?
    @Published private(set) var permissionMode: String = "default"
    @Published private(set) var status: String?
    @Published private(set) var slashCommands: [String] = []

    /// A slash command Claude Code offers in this session.
    struct SlashCommand: Identifiable, Equatable {
        let name: String
        let description: String
        let argumentHint: String
        var id: String { name }
    }

    /// Claude Code's commands with descriptions; until they arrive, the
    /// bare names from the session's init message.
    @Published private(set) var commands: [SlashCommand] = []

    var availableCommands: [SlashCommand] {
        if !commands.isEmpty { return commands }
        return slashCommands.map { SlashCommand(name: $0, description: "", argumentHint: "") }
    }

    private func setCommands(_ list: Any?) {
        let parsed = (list as? [[String: Any]] ?? []).compactMap { c -> SlashCommand? in
            guard let name = c["name"] as? String, !name.isEmpty else { return nil }
            return SlashCommand(name: name.hasPrefix("/") ? String(name.dropFirst()) : name,
                                description: c["description"] as? String ?? "",
                                argumentHint: c["argumentHint"] as? String ?? "")
        }
        if !parsed.isEmpty, parsed != commands { commands = parsed }
    }
    @Published private(set) var turnStarted: Date?

    /// Work Claude Code keeps running between turns (background shells,
    /// subagents, monitors), from its `background_tasks_changed` level.
    struct BackgroundTask: Identifiable, Equatable {
        let id: String
        var description: String
        var type: String
        var started: Date
    }
    @Published private(set) var backgroundTasks: [BackgroundTask] = []

    /// Claude Code's process ended when it shouldn't have (it crashed, or
    /// was killed mid-turn); cleared when it starts again.
    struct Stopped: Equatable {
        let date: Date
        let status: Int32
    }
    @Published private(set) var stopped: Stopped?

    /// Tool calls still running in the current turn, oldest first.
    var runningTools: [ClaudeItem] {
        guard phase == .working else { return [] }
        var running: [ClaudeItem] = []
        for item in items.reversed() {
            if item.startsTurn { break }
            if item.kind == .tool, !item.finalized { running.append(item) }
        }
        return running.reversed()
    }

    /// Claude Code's guess at the next prompt (its prompt suggestions),
    /// shown as ghost text in an empty composer; Tab takes it.
    @Published private(set) var suggestion: String?

    #if DEBUG
    func debugSuggest(_ s: String?) { suggestion = s }
    #endif

    func acceptSuggestion() {
        guard let s = suggestion, draft.isEmpty else { return }
        draft = s
        suggestion = nil
    }

    /// Stop a background task (like killing it in the CLI's task list).
    func stopTask(_ id: String) {
        agent?.send(["type": "stop_task", "taskId": id])
    }
    /// Live step and token count of the running turn.
    let activity = ClaudeTurnActivity()
    @Published var draft: String = ""
    /// Passages of the transcript quoted in the next message (see
    /// `ClaudeQuoteFormat`).
    @Published var quotes: [ClaudeQuote] = []
    /// A quote just added, whose comment field should take the keyboard.
    @Published var quoteToComment: UUID?
    /// The quote whose comment has the keyboard (dictation goes there).
    var commentingQuote: UUID?

    struct ModelOption: Identifiable, Equatable {
        let value: String
        let name: String
        let detail: String
        /// The model `value` stands for ("opus": "claude-opus-5-6").
        var resolved = ""
        /// The reasoning levels it has, lowest first; none if it has none.
        var levels: [String] = []
        /// An earlier model, which Claude Code lists after the current ones.
        var older = false
        var id: String { value }
    }

    /// Remote Control (claude.ai and the Claude app), as /remote-control in
    /// the CLI: this session can be continued from another device.
    enum RemoteControl: Equatable {
        case off
        case connecting
        case on(url: String?)
        case failed(String)

        var isOn: Bool { if case .on = self { return true } else { return false } }
    }

    @Published private(set) var remoteControl: RemoteControl = .off
    /// False when Claude Code says Remote Control can never work here
    /// (e.g. org policy or a third-party API provider).
    @Published private(set) var remoteControlAvailable = true

    /// Turn Remote Control on or off for this session.
    func setRemoteControl(_ enabled: Bool) {
        remoteControlUserChoice = enabled
        remoteControl = enabled ? .connecting : .off
        if let agent, agent.isRunning, !launching {
            agent.send(["type": "remote_control", "enabled": enabled])
        } else if enabled {
            // Starting the session enables it (see remote_control_init).
            start()
        }
    }

    /// What the user last chose for this tab; it outlives agent restarts
    /// (otherwise the user's remoteControlAtStartup setting decides).
    private var remoteControlUserChoice: Bool?

    // MARK: Inspector data

    /// Session totals, as /cost reports them (cumulative across turns).
    struct Usage: Equatable {
        var costUSD: Double = 0
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var cacheWriteTokens = 0
        var turns = 0
        var apiDuration: Double = 0
    }

    @Published private(set) var usage: Usage?

    /// How full the context window is, as /context shows it.
    struct ContextUsage: Equatable {
        struct Category: Equatable, Identifiable {
            let name: String
            let tokens: Int
            let kind: String
            var id: String { name }
        }
        let totalTokens: Int
        let maxTokens: Int
        let percentage: Double
        let categories: [Category]
    }

    @Published private(set) var context: ContextUsage?

    /// Plan usage limits Claude Code reported (rate_limit_event), by window.
    struct RateLimit: Equatable, Identifiable {
        let type: String
        let status: String
        let utilization: Double?
        let resetsAt: Date?
        var id: String { type }

        var title: String {
            switch type {
            case "five_hour": "Current Session"
            case "seven_day": "This Week"
            case "seven_day_opus": "This Week · Opus"
            case "seven_day_sonnet": "This Week · Sonnet"
            case "overage": "Extra Usage"
            default: type.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    @Published private(set) var rateLimits: [RateLimit] = []

    /// Ask Claude Code how full the context window is (only while idle,
    /// so it never competes with a turn).
    func refreshContextUsage() {
        guard let agent, agent.isRunning, !launching, phase == .idle else { return }
        agent.send(["type": "context_usage"])
        // /effort and /model change it from the prompt.
        agent.send(["type": "get_effort"])
    }

    /// Models Claude Code offers (its own list, as in /model).
    @Published private(set) var models: [ModelOption] = []
    /// The project's current git branch, if it's a repository.
    @Published private(set) var branch: String?
    @Published var attachments: [NSImage] = []
    /// Files that aren't images, attached by path: Claude reads them
    /// itself (Read handles PDFs; other formats it converts).
    @Published var files: [URL] = []
    /// Files are being dragged over the composer's text (the conversation
    /// shows "Drop to Attach" there too).
    @Published var filesOverComposer = false
    /// Bumped to move keyboard focus to the composer.
    @Published var composerFocusToken = 0

    let cwd: String

    /// Where a forked conversation came from, read from its transcript:
    /// Claude Code marks each copied entry with the session and message it
    /// was copied from.
    struct ForkOrigin: Equatable {
        let sessionID: String
        /// The source messages, in order; the last one is the fork point.
        let messageUUIDs: [String]
        /// The source conversation's name, as Claude Code saved it.
        let savedTitle: String?
    }

    @Published private(set) var forkOrigin: ForkOrigin?

    /// A reply to bring into view (and briefly highlight), e.g. when the
    /// "Forked from" line of a fork is clicked. The transcript clears it.
    @Published var revealItemID: String?

    /// The item a transcript entry became, if it's shown.
    func item(forEntry uuid: String) -> ClaudeItem? {
        items.first { $0.entryUUID == uuid }
    }

    private var agent: ClaudeAgentProcess?
    /// The Agent SDK the running agent loaded (see `ClaudeSDK`).
    private var sdk: ClaudeSDK.Option?
    /// Claude Code has answered through this agent (any SDK message, model
    /// or command list): its SDK works.
    private var agentAlive = false
    /// Sent to the agent before it was alive: replayed if it's restarted on
    /// another SDK.
    private var sentBeforeAlive: [[String: Any]] = []
    /// An SDK that kept the agent from starting; this agent is the retry on
    /// the next one. Marked bad once the retry comes alive.
    private var suspectSDK: String?
    /// Prompts sent from the composer whose echo hasn't come back yet.
    private var sentPrompts: Set<String> = []
    /// Claude Code's informational lines tied to a tool call, so a later
    /// one for the same call updates the line instead of adding another.
    private var informational: [String: ClaudeItem] = [:]
    /// The session has a name in Claude Code (so Claude Code's own title
    /// isn't applied again).
    private var named = false
    /// A name to give the session once it's running and idle.
    @Published private var pendingName: String?

    /// Claude Code is running for this tab, so other sessions can message it.
    @Published private(set) var sessionRunning = false

    /// What other sessions call this tab right now, when it can receive a
    /// message under its tab name: running, and Claude Code knows it by
    /// that name (not a made-up one, nor one it's about to change).
    var address: String? {
        guard sessionRunning, pendingName == nil, let claudeTitle, !claudeTitle.isEmpty,
              claudeTitle == title else { return nil }
        return claudeTitle
    }
    /// Slash commands Toasty runs without showing them (/rename) whose
    /// result hasn't come back yet.
    private var silentCommands = 0
    private var queued: [[String: Any]] = []
    /// The transcript's prompts still in `queued` (Claude Code is starting
    /// and hasn't been sent them), by prompt id.
    private var unsentItems: [String: ClaudeItem] = [:]
    private var interrupted = false
    /// Claude is working on a turn (from the first prompt sent until the
    /// result with nothing left waiting).
    private var turnRunning = false
    /// Prompts sent that Claude Code hasn't taken up yet, by their id. One
    /// sent while Claude works either joins the running turn (at its next
    /// tool call; no result of its own) or runs as the next turn, so results
    /// can't be counted against prompts: a turn's result ends the work
    /// unless a prompt is still waiting here.
    private var waitingPrompts: Set<String> = [] {
        didSet {
            for (id, item) in queuedItems where !waitingPrompts.contains(id) {
                // Picked up, or dropped with the turn that held it: either
                // way it's no longer waiting in line.
                item.queued = false
                queuedItems[id] = nil
            }
        }
    }
    /// The transcript's dashed prompts, by prompt id, until Claude Code
    /// takes them up.
    private var queuedItems: [String: ClaudeItem] = [:]
    /// The prompt that started the running turn. While it's still in
    /// `waitingPrompts`, Claude Code hasn't taken the turn up at all.
    private var turnPrompt: String?
    /// Counts results, for the check that a waiting prompt did start.
    private var resultCount = 0
    private var lastAssistantText = ""
    /// Claude's events for custom widgets (`ClaudeEventTap`).
    private lazy var eventTap = ClaudeEventTap(self)
    /// Tool items by tool_use id (top level and subagents).
    private var tools: [String: ClaudeItem] = [:]
    /// Streaming content blocks of the current API message, by index.
    private var streaming: [Int: ClaudeItem] = [:]
    private var streamingMessageID: String?

    init(id: UUID = UUID(), cwd: String, sessionID: String? = nil, customTitle: String? = nil, forked: Bool = false) {
        self.id = id
        self.cwd = cwd
        self.sessionID = sessionID
        self.customTitle = customTitle
        // Until Claude Code reports its mode (first turn), show the default
        // it will start in: `permissions.defaultMode` from the settings files.
        if let mode = Self.configuredDefaultMode(cwd: cwd) {
            permissionMode = mode
            if mode == "auto" { autoModeAvailable = true }
        }
        if let sessionID { loadHistory(sessionID, announce: !forked) }
        refreshBranch()
        // Settings ▸ Browser turned on or off: a running Claude Code gets
        // the preview's tools, or loses them, without a restart.
        previewToggle = PreviewSettings.shared.$enabled.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                // `$enabled` fires before the change lands.
                DispatchQueue.main.async { self?.updatePreviewTools() }
            }
    }

    private var previewToggle: AnyCancellable?

    /// Gives the running Claude Code the preview's tools as the setting now
    /// says (none when it's off). Nothing to do before it starts: it starts
    /// with them.
    private func updatePreviewTools() {
        guard agent != nil || launching else { return }
        send(["type": "set_mcp_servers", "servers": PreviewTools.servers()])
    }

    /// Reads the branch from `.git/HEAD` (no git process needed).
    func refreshBranch() {
        var dir = URL(fileURLWithPath: cwd)
        while dir.path != "/" {
            let git = dir.appendingPathComponent(".git")
            var head = git.appendingPathComponent("HEAD")
            // Worktrees: .git is a file pointing at the real git dir.
            if let pointer = try? String(contentsOf: git, encoding: .utf8), pointer.hasPrefix("gitdir:") {
                let path = pointer.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
                head = URL(fileURLWithPath: path, relativeTo: dir).appendingPathComponent("HEAD")
            }
            if let text = try? String(contentsOf: head, encoding: .utf8) {
                let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let b = t.hasPrefix("ref: refs/heads/") ? String(t.dropFirst(16)) : String(t.prefix(7))
                if b != branch { branch = b }
                return
            }
            dir.deleteLastPathComponent()
        }
        if branch != nil { branch = nil }
    }

    /// A readable name for the current model ("Opus 5.5").
    var modelName: String? {
        // Not started yet: the model it will start with.
        guard let model = model ?? (agent == nil && !launching ? DefaultModel.shared.startModel : nil) else {
            // Before the first turn: the model Claude Code's default starts
            // on (as Settings ▸ General names it).
            return DefaultModel.shared.claudeCodeModelName ?? (models.isEmpty ? nil : "Default Model")
        }
        if let m = models.first(where: { $0.value == model }) { return m.name }
        return DefaultModel.shared.name(of: model)
    }

    static func prettyModel(_ id: String) -> String {
        var parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
        // Drop a trailing date stamp (e.g. 20251001).
        if let last = parts.last, last.count == 8, Int(last) != nil { parts.removeLast() }
        guard let family = parts.first else { return id }
        let version = parts.dropFirst().filter { Int($0) != nil }.joined(separator: ".")
        let extra = parts.dropFirst().filter { Int($0) == nil }.joined(separator: " ")
        return [family.capitalized, version, extra].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The model's row in Claude Code's list. Several rows can stand for
    /// one model (its default, "opus"): the one chosen wins.
    var modelOption: ModelOption? {
        let list = models.isEmpty ? DefaultModel.shared.models : models
        let chosen = pickedModel ?? DefaultModel.shared.startModel ?? DefaultModel.claudeCode
        if let m = list.first(where: { $0.value == chosen }),
           model == nil || model == m.value || model == m.resolved
            // Its default can start on another model than its list says.
            || (m.value == DefaultModel.claudeCode && model == DefaultModel.shared.claudeCodeStarted) { return m }
        return list.first { $0.value != DefaultModel.claudeCode && ($0.value == model || $0.resolved == model) }
    }

    /// The reasoning level in effect, as Claude Code reports it (nil until
    /// it has, and for a model without levels).
    @Published private(set) var effort: String?
    /// The level chosen in this tab's menu; it outlives agent restarts.
    private var pickedEffort: String?
    /// Starting with a level (as `startModel`): the first prompt waits for it.
    private var startEffort: String?

    /// The level to show: in effect, or (before the start) what it will be.
    var shownEffort: String? {
        guard let option = modelOption, !option.levels.isEmpty else { return nil }
        guard let level = effort ?? pickedEffort ?? DefaultModel.shared.startEffort
            ?? DefaultModel.shared.defaultLevel(of: option) else { return nil }
        // A level this model doesn't have (Extra high, on an earlier one)
        // runs at High.
        return option.levels.contains(level) ? level : option.levels.contains("high") ? "high" : option.levels.last
    }

    /// No model was chosen, here or in Settings.
    private var onClaudeCodesDefault: Bool { pickedModel == nil && DefaultModel.shared.startModel == nil }

    func setEffort(_ level: String) {
        pickedEffort = level
        effort = level
        send(["type": "set_effort", "effort": level])
    }

    /// The model chosen in this tab's menu; it outlives agent restarts.
    private var pickedModel: String?
    /// The model the starting agent switches to (the one picked in this
    /// tab, else the default from Settings ▸ General) once Claude Code's
    /// model list has arrived. Until then nothing is sent to the agent, so
    /// the first prompt never runs on another model. Claude Code adds a
    /// model it's started with to its own list, so the session starts on
    /// Claude Code's default: only that list says whether the default from
    /// Settings is still offered.
    private var startModel: String?
    /// This launch starts a new session (not a resumed one), so its
    /// `init` names the model Claude Code's default starts on.
    private var freshSession = false

    func setModel(_ value: String) {
        model = value
        pickedModel = value
        // `base`: with no level chosen, the one reported is the model's own.
        send(["type": "set_model", "model": value,
              "base": pickedEffort == nil && DefaultModel.shared.startEffort == nil])
        eventTap.modelChanged(value)
    }

    var projectName: String { (cwd as NSString).lastPathComponent }

    var isBusy: Bool { phase != .idle || !requests.isEmpty }

    // MARK: User actions

    /// Attach files from the picker, a drop or a paste: images go in as
    /// images, anything else by path.
    func attach(_ urls: [URL]) {
        for url in urls {
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            if type?.conforms(to: .image) == true, let image = NSImage(contentsOf: url) {
                attachments.append(image)
            } else if !files.contains(url) {
                files.append(url)
            }
        }
        focusComposer()
    }

    /// How attached files are named in the prompt Claude receives, one per
    /// line after the text. Resumed transcripts are read back with it.
    nonisolated static let attachedFilePrefix = "Attached file: "

    /// A prompt as sent, split into what the user typed and the files.
    nonisolated static func splitAttachedFiles(_ raw: String) -> (text: String, files: [URL]) {
        var lines = raw.components(separatedBy: "\n")
        var files: [URL] = []
        while let last = lines.last, last.hasPrefix(attachedFilePrefix) {
            files.insert(URL(fileURLWithPath: String(last.dropFirst(attachedFilePrefix.count))), at: 0)
            lines.removeLast()
        }
        guard !files.isEmpty else { return (raw, []) }
        return (lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), files)
    }

    func submit() {
        var typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty || !attachments.isEmpty || !files.isEmpty || !quotes.isEmpty else { return }
        if !quotes.isEmpty { typed = ClaudeQuoteFormat.prompt(quotes, typed: typed) }
        let images = attachments
        let attachedFiles = files
        draft = ""
        quotes = []
        attachments = []
        files = []
        // The user is steering this tab themselves now.
        workspace?.pauseTeeUpFeed(for: self, because: "You sent a message there")
        post(typed, images: images, files: attachedFiles)
    }

    /// Send a prompt. `submit` sends the composer's; a preview comment is
    /// sent on its own, leaving whatever is being typed in the composer.
    func post(_ typed: String, images: [NSImage], files attachedFiles: [URL] = []) {
        suggestion = nil

        let item = ClaudeItem(kind: .user, text: typed)
        item.images = images
        item.files = attachedFiles
        items.append(item)

        let paths = attachedFiles.map { Self.attachedFilePrefix + $0.path }.joined(separator: "\n")
        let text = paths.isEmpty ? typed : typed.isEmpty ? paths : typed + "\n\n" + paths

        // Claude Code echoes every prompt back (see the bridge); this id
        // tells Toasty's own prompts apart from messages sent from elsewhere.
        let promptID = UUID().uuidString.lowercased()
        sentPrompts.insert(promptID)
        var message: [String: Any] = ["type": "user", "text": text, "uuid": promptID]
        if !images.isEmpty {
            message["images"] = images.compactMap { image -> [String: String]? in
                guard let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return nil }
                return ["media_type": "image/png", "data": png.base64EncodedString()]
            }
        }
        if turnRunning {
            // Claude is busy: it waits in Claude Code's queue.
            item.queued = true
            queuedItems[promptID] = item
        } else {
            interrupted = false
            turnStarted = Date()
            activity.reset()
            turnPrompt = promptID
            eventTap.turnStarted(prompt: typed, attachments: images.count + attachedFiles.count)
        }
        // A message sent while Claude works is queued by Claude Code: see
        // `waitingPrompts`.
        turnRunning = true
        waitingPrompts.insert(promptID)
        setPhase(.working)
        send(message)
        if queued.contains(where: { $0["uuid"] as? String == promptID }) { unsentItems[promptID] = item }
    }

    /// Stop before Claude Code has started: the prompts it hasn't been sent
    /// go back to the composer and are never sent. (An interrupt would do
    /// nothing, with no turn to stop, and the prompt would run anyway.)
    private func withdrawUnsentPrompts() -> Bool {
        let unsent = queued.compactMap { $0["type"] as? String == "user" ? $0["uuid"] as? String : nil }
        let withdrawn = unsent.compactMap { unsentItems[$0] }
        guard !unsent.isEmpty, withdrawn.count == unsent.count else { return false }
        queued.removeAll { ($0["uuid"] as? String).map(unsent.contains) ?? false }
        unsentItems.removeAll()
        sentPrompts.subtract(unsent)
        waitingPrompts.subtract(unsent)
        items.removeAll { item in withdrawn.contains { $0 === item } }
        // Back in the composer, before anything typed since.
        let texts = withdrawn.map(\.text) + [draft]
        draft = texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
        attachments = withdrawn.flatMap(\.images) + attachments
        files = withdrawn.flatMap(\.files) + files
        turnRunning = false
        turnPrompt = nil
        turnStarted = nil
        interrupted = false
        setPhase(launching ? .starting : .idle)
        focusComposer()
        return true
    }

    /// Stop the current turn, like Esc in the CLI.
    func interrupt() {
        guard phase == .working || !requests.isEmpty else { return }
        if withdrawUnsentPrompts() { return }
        interrupted = true
        // Pending prompts are cancelled by the interrupt itself.
        requests.removeAll()
        workspace?.pauseTeeUpFeed(for: self, because: "Interrupted")
        agent?.send(["type": "interrupt"])
        if let prompt = turnPrompt, turnRunning, !launching, agent?.isRunning == true {
            confirmInterrupt(of: prompt, after: resultCount)
        }
    }

    func respond(to request: ClaudePermissionRequest, _ response: [String: Any]) {
        requests.removeAll { $0.id == request.id }
        // Denying with an interrupt (Esc) ends the turn like the CLI's Esc:
        // "Interrupted · What should Claude do instead?", no error.
        if response["behavior"] as? String == "deny", response["interrupt"] as? Bool == true {
            interrupted = true
        }
        agent?.send(["type": "permission_response", "id": request.id, "response": response])
        eventTap.answered(request, response)
        if phase == .working { reportState() }
    }

    func setPermissionMode(_ mode: String) {
        let previous = permissionMode
        permissionMode = mode
        eventTap.modeChanged(mode)
        send(["type": "set_permission_mode", "mode": mode, "previous": previous])
    }

    /// Auto mode was available when the session started (it's the user's
    /// configured default), so it is offered like the CLI does.
    @Published private(set) var autoModeAvailable = false

    /// The mode changed on Claude Code's side (e.g. after approving a plan).
    func noteModeChange(_ mode: String) {
        permissionMode = mode
        if mode == "auto" { autoModeAvailable = true }
        eventTap.modeChanged(mode)
    }

    /// Cycle permission modes like Shift-Tab in the CLI.
    func cyclePermissionMode() {
        let modes = ["default", "acceptEdits", "plan"] + (autoModeAvailable ? ["auto"] : [])
        let i = modes.firstIndex(of: permissionMode) ?? -1
        setPermissionMode(modes[(i + 1) % modes.count])
    }

    func focusComposer() { composerFocusToken += 1 }

    // MARK: Agent process

    private func send(_ message: [String: Any]) {
        if let agent, agent.isRunning, !launching {
            if !agentAlive { sentBeforeAlive.append(message) }
            agent.send(message)
            return
        }
        queued.append(message)
        if !launching && !(agent?.isRunning ?? false) { startAgent() }
    }

    /// True from starting the agent until the bridge reports it's ready.
    private var launching = false

    private func startAgent() {
        launching = true
        if phase == .idle { setPhase(.starting) }
        ClaudeEnvironment.resolve { [weak self] result in
            guard let self else { return }
            @MainActor func fail(_ error: Error) {
                self.launching = false
                self.queued.removeAll()
                self.append(.error, error.localizedDescription)
                self.setPhase(.idle)
            }
            switch result {
            case .failure(let error):
                fail(error)
            case .success(let env):
                guard env.claude != nil else { fail(ClaudeAgentError.noClaude); return }
                // The best SDK on disk now; a closer match to the installed
                // `claude` downloads in the background for the next tab.
                let sdk = ClaudeSDK.shared.choice(excluding: self.suspectSDK)
                ClaudeSDK.shared.refresh(environment: env)
                let agent = ClaudeAgentProcess(
                    onMessage: { [weak self] in self?.handle($0) },
                    onExit: { [weak self] status, err in self?.agentExited(status, stderr: err) })
                var options: [String: Any] = ["cwd": self.cwd]
                if let id = self.sessionID { options["resume"] = id }
                // Your widgets' folder, so Claude can make or change one from
                // any project without asking for each file.
                let widgets = CustomWidgets.folder.standardizedFileURL.path
                if !(self.cwd + "/").hasPrefix(widgets + "/") { options["additionalDirectories"] = [widgets] }
                self.freshSession = self.sessionID == nil
                // The model picked in this tab, else the default from
                // Settings; neither leaves it to Claude Code.
                self.startModel = self.pickedModel ?? DefaultModel.shared.startModel
                if let model = self.startModel { self.model = model }
                self.startEffort = self.pickedEffort ?? DefaultModel.shared.startEffort
                // The preview's tools, only while the user has it turned on.
                let servers = PreviewTools.servers()
                if !servers.isEmpty { options["mcpServers"] = servers }
                do {
                    try agent.start(environment: env, options: options, sdk: sdk, tag: ProcessReaper.tag(for: self.id))
                    self.agent = agent
                    self.sdk = sdk
                    self.agentAlive = false
                    self.agentUsed = false
                    self.sentBeforeAlive = []
                } catch {
                    fail(error)
                }
            }
        }
    }

    /// Start the agent now (it otherwise starts with the first prompt).
    func start() {
        guard agent == nil, !launching else { return }
        startAgent()
    }

    /// The tab or its workspace is closing: end Claude Code, and stop
    /// whatever it started that's still running (a dev server it left in
    /// the background, say).
    func stop() {
        let pid = agent?.pid
        agent?.terminate()
        agent = nil
        sessionRunning = false
        ProcessReaper.reap(conversation: id, after: pid)
    }

    /// A prompt ran in the agent that's running now.
    private var agentUsed = false
    /// Ending the agent to start it again (see `restartIfUnused`).
    private var restarting = false

    /// Claude Code was updated: a tab that started on the old one and
    /// hasn't been used since starts again, on the new one. What's sent
    /// meanwhile waits for it.
    func restartIfUnused() {
        guard let agent, agent.isRunning, !launching, !agentUsed, !turnRunning, phase == .idle else { return }
        restarting = true
        launching = true
        // The mode belongs to the process: choose it again if it isn't what
        // a session starts in.
        let start = Self.configuredDefaultMode(cwd: cwd) ?? "default"
        if permissionMode != start {
            queued.append(["type": "set_permission_mode", "mode": permissionMode, "previous": start])
        }
        agent.terminate()
    }

    /// The bridge's process, while Claude Code runs for this tab.
    var agentPID: pid_t? { agent?.pid }

    private func agentExited(_ status: Int32, stderr: String) {
        if restarting {
            restarting = false
            // (`stop()` cleared the agent: the tab closed meanwhile.)
            guard agent != nil else { return }
            agent = nil
            sdk = nil
            sessionRunning = false
            remoteControl = .off
            startAgent()
            return
        }
        // A downloaded SDK that died before Claude Code said anything:
        // restart once on the next one, replaying what was sent. (`stop()`
        // clears `agent` first, so closing the tab never lands here.)
        if agent != nil, status != 0, !agentAlive, suspectSDK == nil, let sdk, !sdk.isBundled {
            let replay = sentBeforeAlive + queued
            agent = nil
            self.sdk = nil
            sessionRunning = false
            launching = false
            sentBeforeAlive = []
            queued = replay
            suspectSDK = sdk.version
            startAgent()
            return
        }
        if suspectSDK != nil, !agentAlive { suspectSDK = nil }  // The retry failed too: not the SDK.
        agent = nil
        sessionRunning = false
        remoteControl = .off
        turnRunning = false
        waitingPrompts.removeAll()
        launching = false
        startModel = nil
        startEffort = nil
        effort = nil
        queued.removeAll()
        requests.removeAll()
        workspace?.pauseTeeUpFeed(for: self, because: "Claude Code stopped")
        if phase != .idle || status != 0 {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if status != 0 || phase == .working {
                stopped = Stopped(date: Date(), status: status)
                append(.error, "Claude Code stopped unexpectedly\(status != 0 ? " (exit \(status))" : "").\(detail.isEmpty ? "" : "\n\n" + detail)")
            }
        }
        setPhase(.idle)
    }

    // MARK: Messages from the bridge

    /// Claude Code answered: the SDK works. If this agent is the retry
    /// after another SDK failed to start, that one is bad.
    private func noteAlive() {
        agentAlive = true
        sentBeforeAlive = []
        guard let suspect = suspectSDK, let sdk else { return }
        suspectSDK = nil
        ClaudeSDK.shared.markBad(suspect)
        append(.notice, "Claude Agent SDK \(suspect) couldn't start Claude Code, so this tab restarted with \(sdk.version). Toasty won't use \(suspect) again.")
    }

    /// The agent takes messages now: send what was waiting for it.
    private func agentReady() {
        launching = false
        stopped = nil
        // The level is per process: a new CLI starts with none.
        backgroundTasks = []
        sessionRunning = true
        let pending = queued
        queued.removeAll()
        unsentItems.removeAll()
        setPhase(pending.contains { $0["type"] as? String == "user" } ? .working : .idle)
        if !agentAlive { sentBeforeAlive += pending }
        pending.forEach { agent?.send($0) }
        refreshContextUsage()
        sendPendingName()
    }

    private func handle(_ message: [String: Any]) {
        let type = message["type"] as? String
        activity.heard()
        // (An empty model list is the bridge saying it couldn't get one.)
        if !agentAlive, type == "sdk" || type == "commands"
            || (type == "models" && (message["models"] as? [Any])?.isEmpty == false) { noteAlive() }
        switch type {
        case "ready":
            // With a model or a reasoning level to start on, ready once the
            // model list is in.
            if startModel == nil, startEffort == nil { agentReady() }
        case "sdk":
            if let m = message["message"] as? [String: Any] {
                #if DEBUG
                Self.debugLog(m)
                #endif
                handleSDK(m)
            }
        case "permission_request":
            permissionRequest(message)
        case "mcp_call":
            // A tool of Toasty's own MCP server (the preview).
            let id = message["id"] as? String ?? ""
            PreviewTools.handle(message, from: self) { [weak self] result in
                self?.agent?.send(["type": "mcp_result", "id": id, "result": result])
            }
        case "models":
            models = (message["models"] as? [[String: Any]] ?? []).compactMap { m in
                guard let value = m["value"] as? String else { return nil }
                return ModelOption(value: value,
                                   name: m["displayName"] as? String ?? Self.prettyModel(value),
                                   detail: m["description"] as? String ?? "",
                                   resolved: m["resolvedModel"] as? String ?? "",
                                   levels: m["supportedEffortLevels"] as? [String] ?? [],
                                   older: m["overflow"] as? Bool ?? false)
            }
            DefaultModel.shared.update(models)
            if startModel != nil || startEffort != nil {
                let level = startEffort
                startModel = nil
                startEffort = nil
                // The default from Settings as it is now: `update` put it
                // back to Claude Code's if the model isn't offered anymore.
                model = pickedModel ?? DefaultModel.shared.startModel
                if let model { agent?.send(["type": "set_model", "model": model]) }
                // Its own level first, to know which one is its default.
                agent?.send(["type": "get_effort", "base": true])
                if let level { agent?.send(["type": "set_effort", "effort": level]) }
                agentReady()
            } else {
                agent?.send(["type": "get_effort", "base": true])
            }
        case "effort":
            let level = message["effort"] as? String
            if message["base"] as? Bool == true, let level, let id = message["model"] as? String {
                DefaultModel.shared.noteDefaultLevel(level, of: id)
                if freshSession, onClaudeCodesDefault { DefaultModel.shared.noteClaudeCodeStarted(id) }
                // Chosen meanwhile: that one's own report follows.
                if (pickedEffort ?? DefaultModel.shared.startEffort) != nil { return }
            }
            if level != effort { effort = level }
        case "commands":
            setCommands(message["commands"])
        case "permission_cancel":
            // Answered elsewhere too (e.g. from Remote Control).
            requests.removeAll { $0.id == message["id"] as? String }
            reportState()
        case "context_usage":
            guard let u = message["usage"] as? [String: Any] else { return }
            context = ContextUsage(
                totalTokens: u["totalTokens"] as? Int ?? 0,
                maxTokens: u["maxTokens"] as? Int ?? 0,
                percentage: u["percentage"] as? Double ?? Double(u["percentage"] as? Int ?? 0),
                categories: (u["categories"] as? [[String: Any]] ?? []).compactMap { c in
                    guard let name = c["name"] as? String else { return nil }
                    return .init(name: name, tokens: c["tokens"] as? Int ?? 0, kind: c["kind"] as? String ?? "used")
                })
            eventTap.usageChanged()
        case "remote_control_init":
            remoteControlAvailable = message["available"] as? Bool ?? true
            // Like the CLI: start Remote Control with the session when the
            // user's settings say so, unless they turned it off for this tab.
            if remoteControlAvailable,
               remoteControlUserChoice ?? (message["autoEnable"] as? Bool ?? false) {
                remoteControl = .connecting
                agent?.send(["type": "remote_control", "enabled": true])
            }
        case "remote_control":
            if let error = message["error"] as? String {
                remoteControl = .failed(error)
            } else if message["enabled"] as? Bool == true {
                remoteControl = .on(url: message["sessionURL"] as? String)
            } else {
                remoteControl = .off
            }
        case "permission_mode_set":
            // Claude Code's answer: the mode in effect, which can differ from
            // the one chosen. Shown, unless another mode was chosen since.
            if let mode = message["mode"] as? String, let requested = message["requested"] as? String {
                if mode == "auto" { autoModeAvailable = true }  // known to work now (⇧⇥, plan approval)
                if permissionMode == requested, mode != requested { noteModeChange(mode) }
            }
        case "permission_mode_refused":
            // Claude Code kept its mode: the menu shows it again (unless
            // another mode was chosen since), and says why.
            if let mode = message["mode"] as? String, permissionMode == mode,
               let previous = message["previous"] as? String {
                noteModeChange(previous)
            }
            append(.error, message["message"] as? String ?? "Claude Code couldn't change the permission mode.")
        case "error":
            append(.error, message["message"] as? String ?? "Unknown error")
            if message["fatal"] as? Bool == true { setPhase(.idle) }
        case "end":
            // The query finished (stdin closed or the session ended).
            backgroundTasks = []
            suggestion = nil
            setPhase(.idle)
        default:
            break
        }
    }

    /// Mark the reply ending the turn that started after the last prompt.
    private func markTurnEnd(at date: Date, duration: Int?) {
        let start = (items.lastIndex { $0.startsTurn } ?? -1) + 1
        markTurnEnd(in: items[start...], at: date, duration: duration)
    }

    private func markTurnEnd(in turn: ArraySlice<ClaudeItem>, at date: Date?, duration: Int?) {
        let replies = turn.filter { $0.kind == .assistant && !$0.text.isEmpty }
        guard let last = replies.last else { return }
        last.turnText = replies.map(\.text).joined(separator: "\n\n")
        last.turnDuration = duration
        last.finishedAt = date ?? last.date
        last.endsTurn = true
    }

    private static let isoDate: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private func readUsage(_ m: [String: Any]) {
        var u = Usage()
        u.costUSD = m["total_cost_usd"] as? Double ?? 0
        for (_, value) in m["modelUsage"] as? [String: Any] ?? [:] {
            guard let mu = value as? [String: Any] else { continue }
            u.inputTokens += mu["inputTokens"] as? Int ?? 0
            u.outputTokens += mu["outputTokens"] as? Int ?? 0
            u.cacheReadTokens += mu["cacheReadInputTokens"] as? Int ?? 0
            u.cacheWriteTokens += mu["cacheCreationInputTokens"] as? Int ?? 0
        }
        u.turns = (usage?.turns ?? 0) + 1
        u.apiDuration = (usage?.apiDuration ?? 0) + (m["duration_api_ms"] as? Double ?? 0) / 1000
        if u.costUSD > 0 || u.inputTokens > 0 { usage = u }
    }

    #if DEBUG
    /// Non-streaming SDK messages, for inspecting what Claude Code sends
    /// (`$TMPDIR/toasty-sdk.log`).
    private static func debugLog(_ m: [String: Any]) {
        guard m["type"] as? String != "stream_event",
              let data = try? JSONSerialization.data(withJSONObject: m),
              let url = Optional(URL(fileURLWithPath: NSTemporaryDirectory() + "toasty-sdk.log")) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); h.write(Data("\n".utf8)); try? h.close()
        } else {
            try? (data + Data("\n".utf8)).write(to: url)
        }
    }
    #endif

    private func permissionRequest(_ m: [String: Any]) {
        guard let id = m["id"] as? String, let tool = m["toolName"] as? String else { return }
        let request = ClaudePermissionRequest(
            id: id,
            toolName: tool,
            input: m["input"] as? [String: Any] ?? [:],
            toolUseID: m["toolUseID"] as? String,
            suggestions: m["suggestions"] as? [[String: Any]] ?? [],
            decisionReason: m["decisionReason"] as? String,
            blockedPath: m["blockedPath"] as? String,
            title: m["title"] as? String,
            description: m["description"] as? String)
        requests.append(request)
        reportState()
        eventTap.waiting(request)

        notify(title: "Claude Code needs you", body: request.summary)
    }

    /// Handles one SDK message. Also used to replay a saved transcript, so it
    /// must not have side effects beyond the transcript when `live` is false.
    private func handleSDK(_ m: [String: Any], live: Bool = true) {
        let parent = m["parent_tool_use_id"] as? String
        // (A silent /rename's result isn't a turn.)
        if live, !(m["type"] as? String == "result" && silentCommands > 0
                   && (m["result"] as? String)?.hasPrefix("Session renamed") == true) {
            eventTap.sdk(m, interrupted: interrupted)
        }

        // A turn Toasty didn't start (a prompt sent through Remote Control):
        // show it as working, like one typed here.
        if live, phase != .working, !turnRunning,
           ["stream_event", "assistant"].contains(m["type"] as? String ?? ""),
           (m["message"] as? [String: Any])?["model"] as? String != "<synthetic>" {
            interrupted = false
            turnStarted = Date()
            activity.reset()
            suggestion = nil
            turnRunning = true
            setPhase(.working)
        }

        switch m["type"] as? String {
        case "conversation_reset":
            // /clear: Claude Code dropped the conversation and starts a new
            // session (its init follows with the new id). The tab starts
            // over too.
            guard live else { return }
            clearTranscript()
        case "system":
            switch m["subtype"] as? String {
            case "init":
                agentUsed = true
                if let id = m["session_id"] as? String, id != sessionID {
                    sessionID = id
                    stateDidChange()
                }
                model = m["model"] as? String
                // A new session starts on Claude Code's default: remember
                // which model that is, for the labels (DefaultModel).
                // (Not one switched to before the first prompt.)
                if freshSession, onClaudeCodesDefault, let model { DefaultModel.shared.noteClaudeCodeStarted(model) }
                freshSession = false
                if let mode = m["permissionMode"] as? String {
                    permissionMode = mode
                    if mode == "auto" { autoModeAvailable = true }
                }
                slashCommands = m["slash_commands"] as? [String] ?? []
            case "commands_changed":
                setCommands(m["commands"])
            case "background_tasks_changed":
                guard live else { return }
                let old = Dictionary(backgroundTasks.map { ($0.id, $0.started) }, uniquingKeysWith: { a, _ in a })
                backgroundTasks = (m["tasks"] as? [[String: Any]] ?? []).compactMap { t in
                    // Housekeeping (watchers, hidden tasks) isn't activity.
                    guard let id = t["task_id"] as? String, t["ambient"] as? Bool != true else { return nil }
                    return BackgroundTask(id: id, description: t["description"] as? String ?? "",
                                          type: t["task_type"] as? String ?? "", started: old[id] ?? Date())
                }
            case "session_title_changed":
                // Renamed (by Toasty, or /rename typed in the composer).
                if let t = m["title"] as? String, !t.isEmpty {
                    named = true
                    if t != claudeTitle { claudeTitle = t }
                }
            case "compact_boundary":
                append(.notice, "Conversation compacted")
            case "status":
                status = (m["status"] as? String) == "compacting" ? "Compacting conversation…" : nil
            case "local_command_output":
                if let text = m["content"] as? String, !text.isEmpty { append(.notice, text) }
            case "api_retry":
                let attempt = m["attempt"] as? Int
                status = "Retrying\(attempt.map { " (attempt \($0))" } ?? "")…"
            case "informational":
                // Claude Code's banner lines: hook feedback, status notes,
                // warnings such as a settings file that failed validation.
                // `info` only shows in the CLI's transcript mode.
                guard let raw = m["content"] as? String, !raw.isEmpty else { return }
                let text = Self.plainWarning(raw)
                let kind: ClaudeItem.Kind
                switch m["level"] as? String {
                case "warning": kind = .warning
                case "notice", "suggestion": kind = .notice
                default: return
                }
                // Progress for the same tool call updates one line.
                if let toolUseID = m["tool_use_id"] as? String {
                    if let item = informational[toolUseID], item.kind == kind {
                        item.text = text
                        return
                    }
                    append(kind, text)
                    informational[toolUseID] = items.last
                } else {
                    append(kind, text)
                }
            default:
                break
            }

        case "stream_event":
            guard live, parent == nil, let event = m["event"] as? [String: Any] else { return }
            streamEvent(event)

        case "assistant":
            guard let message = m["message"] as? [String: Any] else { return }
            // Claude Code's own placeholder replies (e.g. "No response
            // requested." after an interrupt); the CLI doesn't show them.
            // A slash command's output (/context, /cost…) also comes as a
            // synthetic reply; show it like the CLI does.
            if message["model"] as? String == "<synthetic>",
               silentCommands > 0 || items.last(where: { $0.kind == .user })?.text.hasPrefix("/") != true { return }
            let messageID = message["id"] as? String
            let content = message["content"] as? [[String: Any]] ?? []
            if let parent {
                subagentContent(content, parent: parent)
                return
            }
            for block in content { assistantBlock(block, messageID: messageID, uuid: m["uuid"] as? String) }
            if let error = m["error"] as? String, live {
                append(.error, ClaudeToolInfo.describeAssistantError(error))
            }

        case "user":
            guard let message = m["message"] as? [String: Any] else { return }
            if live, m["isReplay"] as? Bool == true {
                // The echo of a prompt typed here: already shown.
                if let id = m["uuid"] as? String, sentPrompts.remove(id) != nil {
                    waitingPrompts.remove(id)
                    return
                }
                if silentCommands > 0, (message["content"] as? String)?.contains("<command-name>/rename</command-name>") == true { return }
            }
            if let peer = Self.peerMessage(m) {
                guard parent == nil else { return }
                let item = ClaudeItem(kind: .peer, text: peer.body)
                item.sender = peer.name
                items.append(item)
                return
            }
            // Other context Claude Code adds (reminders, notices): not shown.
            if m["isMeta"] as? Bool == true { return }
            let toolUseResult = m["tool_use_result"] ?? m["toolUseResult"]
            if let text = message["content"] as? String {
                if !live || m["isReplay"] as? Bool == true { userText(text) }
                return
            }
            let replaying = parent == nil && (!live || m["isReplay"] as? Bool == true)
            let before = items.count
            var images: [NSImage] = []
            for block in message["content"] as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "image":
                    // What you attached, so a past message shows it again.
                    if replaying, let source = block["source"] as? [String: Any],
                       let b64 = source["data"] as? String,
                       let data = Data(base64Encoded: b64), let image = NSImage(data: data) {
                        images.append(image)
                    }
                case "tool_result":
                    guard let id = block["tool_use_id"] as? String, let item = tools[id] else { continue }
                    let text = Self.resultText(block["content"])
                    // Claude Code's rejection notice is addressed to Claude;
                    // show the user what happened instead (like the CLI).
                    item.result = text.hasPrefix("The user doesn't want to proceed with this tool use") ? "You rejected this." : text
                    item.resultIsError = block["is_error"] as? Bool ?? false
                    // An image Claude looked at (Read of a .png): shown under the tool line.
                    item.images = Self.resultImages(block["content"])
                    if parent == nil { item.toolUseResult = toolUseResult }
                    item.finalized = true
                case "text":
                    if replaying, let t = block["text"] as? String { userText(t) }
                default:
                    break
                }
            }
            if !images.isEmpty {
                if items.count > before, let item = items[before...].last(where: { $0.kind == .user }) {
                    item.images = images
                } else {
                    let item = ClaudeItem(kind: .user, text: "")
                    item.images = images
                    items.append(item)
                }
            }

        case "prompt_suggestion":
            guard live, phase == .idle, let text = m["suggestion"] as? String else { return }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            suggestion = t.isEmpty ? nil : t

        case "rate_limit_event":
            guard live, let info = m["rate_limit_info"] as? [String: Any] else { return }
            let limit = RateLimit(type: info["rateLimitType"] as? String ?? "five_hour",
                                  status: info["status"] as? String ?? "allowed",
                                  utilization: info["utilization"] as? Double,
                                  resetsAt: (info["resetsAt"] as? Double).map { Date(timeIntervalSince1970: $0) })
            var list = rateLimits.filter { $0.type != limit.type }
            list.append(limit)
            rateLimits = list.sorted { $0.type < $1.type }
            eventTap.usageChanged()

        case "command_lifecycle":
            // Claude Code took a prompt up (or dropped it): no longer waiting.
            guard live, let id = m["command_uuid"] as? String, m["state"] as? String != "queued" else { return }
            waitingPrompts.remove(id)

        case "tool_progress":
            if let id = m["tool_use_id"] as? String { tools[id]?.elapsed = m["elapsed_time_seconds"] as? Double }

        case "result":
            guard live else { return }
            // A silent /rename finished: not a turn of the conversation.
            if silentCommands > 0, (m["result"] as? String)?.hasPrefix("Session renamed") == true {
                silentCommands -= 1
                return
            }
            readUsage(m)
            finishStreaming()
            status = nil
            let subtype = m["subtype"] as? String ?? ""
            let isError = m["is_error"] as? Bool ?? false
            if !interrupted, subtype != "success" || isError {
                let errors = (m["errors"] as? [String])?.joined(separator: "\n")
                let detail = (m["result"] as? String) ?? errors ?? subtype
                append(.error, detail.isEmpty ? "Claude Code stopped with an error." : detail)
            }
            let wasInterrupted = interrupted
            resultCount += 1
            // Pending prompts are cancelled by an interrupt.
            if wasInterrupted { waitingPrompts.removeAll() }
            if !waitingPrompts.isEmpty {
                // The next queued message is starting.
                turnStarted = Date()
                activity.reset()
                confirmNextTurn(waiting: waitingPrompts, after: resultCount)
                return
            }
            turnRunning = false
            markTurnEnd(at: Date(), duration: turnStarted.map { max(1, Int(Date().timeIntervalSince($0))) })
            refreshBranch()
            workspace?.changes.refresh()
            // The preview (if it's on and showing a page) shows the result.
            if let workspace { PreviewStore.shared.turnEnded(in: workspace) }
            turnStarted = nil
            interrupted = false
            requests.removeAll()
            setPhase(.idle)
            refreshContextUsage()
            sendPendingName()
            adoptClaudeTitle()
            let summary = (m["result"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? lastAssistantText
            // Auto-Send into this tab: it speaks up when it pauses or is
            // done, not after every prompt.
            let feed = workspace?.teeUpTurnEnded(self, cleanly: !wasInterrupted && subtype == "success" && !isError,
                                                 interrupted: wasInterrupted, reply: summary) ?? .notFeeding
            if wasInterrupted {
                append(.notice, "Interrupted · What should Claude do instead?")
            } else if subtype == "success" && !isError {
                if feed != .goingOn {
                    notify(title: "\(feed == .done ? "Auto-Send finished" : "Claude Code finished") · \(projectName)",
                           body: String(summary.prefix(600)).isEmpty ? "Done" : String(summary.prefix(600)))
                }
            } else {
                notify(title: "Claude Code stopped · \(projectName)", body: (m["result"] as? String) ?? subtype, stopped: true)
            }

        default:
            break
        }
    }

    private func streamEvent(_ e: [String: Any]) {
        switch e["type"] as? String {
        case "message_start":
            finishStreaming()
            streamingMessageID = (e["message"] as? [String: Any])?["id"] as? String
            activity.messageStarted()
        case "content_block_start":
            guard let index = e["index"] as? Int, let block = e["content_block"] as? [String: Any] else { return }
            activity.blockStarted(block["type"] as? String ?? "")
            switch block["type"] as? String {
            case "text":
                let item = ClaudeItem(kind: .assistant, finalized: false)
                item.messageID = streamingMessageID
                streaming[index] = item
                items.append(item)
            case "thinking":
                let item = ClaudeItem(kind: .thinking, finalized: false)
                item.messageID = streamingMessageID
                streaming[index] = item
                items.append(item)
            case "tool_use":
                guard let id = block["id"] as? String else { return }
                let item = ClaudeItem.tool(id: id, name: block["name"] as? String ?? "Tool", input: [:], finalized: false)
                item.started = Date()
                item.messageID = streamingMessageID
                tools[id] = item
                streaming[index] = item
                items.append(item)
            default:
                break
            }
        case "content_block_delta":
            guard let index = e["index"] as? Int, let delta = e["delta"] as? [String: Any],
                  let item = streaming[index] else { return }
            switch delta["type"] as? String {
            case "text_delta":
                let t = delta["text"] as? String ?? ""
                item.text += t
                activity.streamed(t.count)
            case "thinking_delta":
                let t = delta["thinking"] as? String ?? ""
                item.text += t
                activity.streamed(t.count)
            case "input_json_delta":
                let t = delta["partial_json"] as? String ?? ""
                activity.streamed(t.count)
            default: break
            }
        case "message_delta":
            if let tokens = (e["usage"] as? [String: Any])?["output_tokens"] as? Int { activity.messageUsage(tokens) }
        case "message_stop":
            activity.messageStopped()
        default:
            break
        }
    }

    private func assistantBlock(_ block: [String: Any], messageID: String?, uuid: String?) {
        switch block["type"] as? String {
        case "text":
            let text = block["text"] as? String ?? ""
            lastAssistantText = text
            if let item = streaming.values.first(where: { $0.kind == .assistant && !$0.finalized && $0.messageID == messageID }) {
                item.text = text
                item.entryUUID = uuid
                item.finalized = true
            } else if !text.isEmpty {
                let item = ClaudeItem(kind: .assistant, text: text)
                item.entryUUID = uuid
                items.append(item)
            }
        case "thinking":
            let text = block["thinking"] as? String ?? ""
            if let item = streaming.values.first(where: { $0.kind == .thinking && !$0.finalized && $0.messageID == messageID }) {
                if !text.isEmpty { item.text = text }
                item.finalized = true
            } else if !text.isEmpty {
                items.append(ClaudeItem(kind: .thinking, text: text))
            }
        case "redacted_thinking":
            break
        case "tool_use":
            guard let id = block["id"] as? String else { return }
            let name = block["name"] as? String ?? "Tool"
            let input = block["input"] as? [String: Any] ?? [:]
            if let item = tools[id] {
                item.input = input
                if item.toolName.isEmpty { item.toolName = name }
            } else {
                let item = ClaudeItem.tool(id: id, name: name, input: input, finalized: false)
                if phase == .working { item.started = Date() }
                tools[id] = item
                items.append(item)
            }
        default:
            break
        }
    }

    private func subagentContent(_ content: [[String: Any]], parent: String) {
        guard let parentItem = tools[parent] else { return }
        for block in content where block["type"] as? String == "tool_use" {
            guard let id = block["id"] as? String, tools[id] == nil else { continue }
            let item = ClaudeItem.tool(
                id: id, name: block["name"] as? String ?? "Tool",
                input: block["input"] as? [String: Any] ?? [:], finalized: false)
            if phase == .working { item.started = Date() }
            tools[id] = item
            parentItem.children.append(item)
        }
    }

    private func finishStreaming() {
        for item in streaming.values where !item.finalized && item.kind != .tool {
            item.finalized = true
        }
        streaming.removeAll()
    }

    private func userText(_ raw: String) {
        // Slash commands are saved as tagged text; show them as typed.
        if let name = Self.tag("command-name", in: raw) {
            let args = Self.tag("command-args", in: raw) ?? ""
            items.append(ClaudeItem(kind: .user, text: args.isEmpty ? name : "\(name) \(args)"))
            return
        }
        if let out = Self.tag("local-command-stdout", in: raw) {
            if !out.isEmpty { append(.notice, out) }
            return
        }
        // Claude Code telling Claude how a background task ended; the user
        // gets its one-line summary, not the markup.
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<task-notification>") {
            if let summary = Self.tag("summary", in: raw), !summary.isEmpty { append(.notice, summary) }
            return
        }
        if raw.hasPrefix("<") && (raw.contains("<system-reminder>") || raw.hasPrefix("<local-command") || raw.hasPrefix("<command-message>")) {
            return
        }
        if raw.hasPrefix("[Request interrupted by user") {
            append(.notice, "Interrupted")
            return
        }
        let (text, files) = Self.splitAttachedFiles(raw)
        let item = ClaudeItem(kind: .user, text: text)
        item.files = files
        items.append(item)
    }

    /// Claude Code's warnings that are written for hook authors, in plain
    /// words. Its cap on a Stop hook (a /goal that isn't met keeps sending
    /// Claude back) names `stop_hook_active` and an environment variable.
    nonisolated static func plainWarning(_ text: String) -> String {
        let cap = #"^A hook blocked the turn from ending (\d+) consecutive times"#
        if let r = text.range(of: cap, options: .regularExpression) {
            let n = text[r].split(separator: " ").first { Int($0) != nil }.map(String.init) ?? "several"
            return "Claude kept trying to stop, but the goal isn't met. It gave up after \(n) tries."
        }
        return text
    }

    /// A message another session sent (Claude Code marks it with an origin
    /// of kind "peer" carrying the sender's name and the text).
    nonisolated static func peerMessage(_ m: [String: Any]) -> (name: String, body: String)? {
        guard let origin = m["origin"] as? [String: Any], origin["kind"] as? String == "peer" else { return nil }
        let name = origin["name"] as? String ?? "another session"
        return (name, (origin["body"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// After /clear: an empty tab. It keeps its name, as Claude Code gives
    /// the new session the old one's.
    private func clearTranscript() {
        items.removeAll()
        informational.removeAll()
        suggestion = nil
        revealItemID = nil
        forkOrigin = nil
    }

    /// Shows an error in the transcript (Toasty's own, e.g. a failed fork).
    func showError(_ text: String) { append(.error, text) }

    private func append(_ kind: ClaudeItem.Kind, _ text: String) {
        items.append(ClaudeItem(kind: kind, text: text))
        // Any error here (a turn's, or Claude Code not starting) stops
        // prompts being sent to this tab automatically.
        if kind == .error { workspace?.pauseTeeUpFeed(for: self, because: "Claude stopped with an error") }
    }

    static func resultText(_ content: Any?) -> String {
        if let s = content as? String { return s }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { b -> String? in
                switch b["type"] as? String {
                case "text": return b["text"] as? String
                case "image": return "[image]"
                default: return nil
                }
            }.joined(separator: "\n")
        }
        return ""
    }

    /// The images in a tool result's content blocks.
    static func resultImages(_ content: Any?) -> [NSImage] {
        guard let blocks = content as? [[String: Any]] else { return [] }
        return blocks.compactMap { b in
            guard b["type"] as? String == "image", let source = b["source"] as? [String: Any],
                  let b64 = source["data"] as? String, let data = Data(base64Encoded: b64) else { return nil }
            return NSImage(data: data)
        }
    }

    private static func tag(_ name: String, in text: String) -> String? {
        guard let start = text.range(of: "<\(name)>"),
              let end = text.range(of: "</\(name)>", range: start.upperBound..<text.endIndex) else { return nil }
        return String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: History

    /// Shows the saved conversation of a resumed session. Claude Code keeps
    /// it in `~/.claude/projects/<project>/<session>.jsonl`; its entries have
    /// the same shape as SDK messages.
    private func loadHistory(_ id: String, announce: Bool) {
        guard let url = Activity.transcriptURL(for: id),
              let data = try? Data(contentsOf: url) else { return }
        let lines = Self.lines(data)
        forkOrigin = Self.forkOrigin(lines)
        let titles = Self.savedTitles(lines)
        let user = customTitle.flatMap { $0.isEmpty ? nil : $0 }
        if let custom = titles.custom {
            claudeTitle = custom
            named = true
            // Named in Toasty but not (yet) in Claude Code.
            if let user, user != custom { pendingName = user }
        } else if let name = user ?? titles.ai {
            claudeTitle = titles.ai
            named = true
            pendingName = name
        }
        // Only the tail: long sessions would take a while to lay out.
        for line in lines.suffix(1500) {
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if entry["isSidechain"] as? Bool == true { continue }
            // Renames (Toasty names sessions with /rename): the tab's name
            // shows them, not the transcript.
            if line.range(of: Data("<command-name>/rename</command-name>".utf8)) != nil
                || line.range(of: Data("Session renamed to:".utf8)) != nil,
               ["user", "system"].contains(entry["type"] as? String ?? "") { continue }
            // The /clear that started this session: the tab shows it empty.
            if entry["type"] as? String == "user",
               line.range(of: Data("<command-name>/clear</command-name>".utf8)) != nil { continue }
            if entry["isMeta"] as? Bool == true, Self.peerMessage(entry) == nil { continue }
            if entry["isCompactSummary"] as? Bool == true { continue }
            switch entry["type"] as? String {
            case "user", "assistant":
                let before = items.count
                handleSDK(entry, live: false)
                if items.count > before, let ts = entry["timestamp"] as? String, let date = Self.isoDate.date(from: ts) {
                    for item in items[before...] { item.date = date }
                }
            case "system":
                switch entry["subtype"] as? String {
                case "compact_boundary":
                    append(.notice, "Conversation compacted")
                case "local_command":
                    // A slash command's output, as the CLI shows it.
                    let text = (entry["content"] as? String ?? "")
                        .replacingOccurrences(of: #"</?local-command-std(out|err)>"#, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let item = ClaudeItem(kind: .assistant, text: text)
                        if let ts = entry["timestamp"] as? String { item.date = Self.isoDate.date(from: ts) }
                        items.append(item)
                    }
                default:
                    break
                }
            default:
                break
            }
        }
        // Anything left unfinished (e.g. a tool call interrupted by quitting).
        for item in items where !item.finalized { item.finalized = true }
        // Each earlier turn's last reply gets its actions and time.
        var start = 0
        for (i, item) in items.enumerated() where item.startsTurn {
            if i > start { markTurnEnd(in: items[start..<i], at: nil, duration: nil) }
            start = i + 1
        }
        if start < items.count { markTurnEnd(in: items[start...], at: nil, duration: nil) }
        if announce, !items.isEmpty { append(.notice, "Resumed session") }
    }

    /// A transcript's lines (empty ones dropped). `memchr`, not
    /// `Data.split`: split walks byte by byte, 0.4 s for a 100 MB
    /// transcript, and this runs on the main thread for each restored tab.
    nonisolated static func lines(_ data: Data) -> [Data.SubSequence] {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Data.SubSequence] in
            guard let base = bytes.baseAddress else { return [] }
            var lines: [Data.SubSequence] = []
            var i = 0
            while i < bytes.count {
                let end = memchr(base + i, 0x0A, bytes.count - i).map { base.distance(to: $0) } ?? bytes.count
                if end > i { lines.append(data[(data.startIndex + i)..<(data.startIndex + end)]) }
                i = end + 1
            }
            return lines
        }
    }

    /// The fork origin recorded in a transcript (its copied entries carry
    /// `forkedFrom`), and the source's name from the source transcript.
    private static func forkOrigin(_ lines: [Data.SubSequence]) -> ForkOrigin? {
        var source: String?
        var uuids: [String] = []
        for line in lines {
            // Copied entries come first; stop at the first one that isn't.
            guard line.range(of: Data(#""forkedFrom""#.utf8)) != nil else {
                if source != nil { break } else { continue }
            }
            guard let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let from = entry["forkedFrom"] as? [String: Any],
                  let sid = from["sessionId"] as? String else { continue }
            if source == nil { source = sid }
            guard sid == source else { break }
            if let m = from["messageUuid"] as? String { uuids.append(m) }
        }
        guard let source else { return nil }
        return ForkOrigin(sessionID: source, messageUUIDs: uuids, savedTitle: savedTitle(of: source))
    }

    /// A session's name as Claude Code saved it (its latest custom or AI
    /// title), without parsing the whole transcript.
    nonisolated static func savedTitle(of sessionID: String) -> String? {
        guard let url = Activity.transcriptURL(for: sessionID),
              let data = try? Data(contentsOf: url) else { return nil }
        let t = savedTitles(lines(data))
        return t.custom ?? t.ai
    }

    /// The latest name (/rename, fork) and Claude Code's own title in a
    /// transcript.
    nonisolated static func savedTitles(_ lines: [Data.SubSequence]) -> (custom: String?, ai: String?) {
        var custom: String?, ai: String?
        for line in lines.reversed() {
            let c = custom == nil && line.range(of: Data(#""customTitle""#.utf8)) != nil
            let a = ai == nil && line.range(of: Data(#""aiTitle""#.utf8)) != nil
            guard c || a, let entry = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            if c, let t = entry["customTitle"] as? String, !t.isEmpty { custom = t }
            if a, let t = entry["aiTitle"] as? String, !t.isEmpty { ai = t }
            if custom != nil && ai != nil { break }
        }
        return (custom, ai)
    }

    // MARK: Session name

    /// Claude Code writes its title for a conversation to the transcript
    /// shortly after the first reply (it isn't sent on the stream). Once it
    /// exists, it becomes the session's name, once.
    private func adoptClaudeTitle(retry: Bool = true) {
        guard !named, let id = sessionID else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, !self.named, self.sessionID == id else { return }
            let lines = Activity.transcriptURL(for: id).flatMap { try? Data(contentsOf: $0) }.map(Self.lines) ?? []
            let t = Self.savedTitles(lines)
            if let custom = t.custom {
                self.named = true
                self.claudeTitle = custom
            } else if let ai = t.ai {
                self.claudeTitle = ai
                self.applyName(self.customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? ai)
            } else if retry {
                self.adoptClaudeTitle(retry: false)
            }
        }
    }

    /// Give the session this name in Claude Code (like /rename), now if
    /// it's running and idle, else as soon as it is.
    private func applyName(_ name: String) {
        named = true
        pendingName = name
        sendPendingName()
    }

    private func sendPendingName() {
        guard let name = pendingName, let agent, agent.isRunning, !launching,
              phase == .idle, !turnRunning, requests.isEmpty else { return }
        pendingName = nil
        let id = UUID().uuidString.lowercased()
        sentPrompts.insert(id)
        silentCommands += 1
        // Names are one line.
        let clean = name.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        agent.send(["type": "user", "text": "/rename \(clean)", "uuid": id])
    }

    /// After a result that left prompts waiting: they start at once, so if
    /// none has a little later (and nothing else finished), Claude Code
    /// isn't going to run them. Say the turn is over rather than show
    /// "working" for good.
    private func confirmNextTurn(waiting: Set<String>, after count: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.turnRunning, self.resultCount == count,
                      self.waitingPrompts == waiting, self.requests.isEmpty else { return }
                self.waitingPrompts.removeAll()
                self.turnRunning = false
                self.finishStreaming()
                self.markTurnEnd(at: Date(), duration: nil)
                self.turnStarted = nil
                self.setPhase(.idle)
                self.refreshContextUsage()
            }
        }
    }

    /// After Stop: Claude Code answers an interrupt with the turn's result.
    /// If it never took the turn's prompt up, it has nothing to interrupt
    /// and no result is coming, so end the turn here rather than show
    /// "working" (with a Stop that does nothing) for good.
    private func confirmInterrupt(of prompt: String, after count: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.turnRunning, self.interrupted, self.resultCount == count,
                      self.turnPrompt == prompt, self.waitingPrompts.contains(prompt) else { return }
                self.waitingPrompts.removeAll()
                self.turnRunning = false
                self.finishStreaming()
                self.markTurnEnd(at: Date(), duration: nil)
                self.turnStarted = nil
                self.interrupted = false
                self.requests.removeAll()
                self.setPhase(.idle)
                self.append(.error, "Claude Code never picked up that message, so there was nothing to stop. Send it again.")
                self.refreshContextUsage()
            }
        }
    }

    // MARK: State reporting (sidebar, tab, dock, sounds, keep awake)

    private func setPhase(_ p: Phase) {
        guard phase != p else { reportState(); return }
        phase = p
        reportState()
    }

    private var reportedState: String?

    /// Tell Toasty's activity hub (sidebar, dock badge, keep-awake, quit
    /// warnings) what Claude is doing in this conversation.
    func reportState() {
        let state = !requests.isEmpty ? "waiting" : (phase == .working ? "working" : "idle")
        guard state != reportedState || state == "working" else { return }
        reportedState = state
        Activity.shared.setAgentState(self, state)
    }

    /// Auto-Send paused by itself in this tab, between turns (nothing
    /// else would say so).
    func notifyTeeUpPaused(_ reason: String) {
        Activity.shared.present(source: self, title: "Auto-Send paused · \(projectName)", body: reason, paused: true)
    }

    private func notify(title: String, body rawBody: String, stopped: Bool = false) {
        // Plain text for banners and the sidebar: drop Markdown markers.
        let body = rawBody
            .replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[`*_]{1,3}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        Activity.shared.present(source: self, title: title, body: body, stopped: stopped)
    }

    private func stateDidChange() {
        workspace?.store?.setNeedsSave()
    }

    /// `permissions.defaultMode` as Claude Code resolves it: local, then
    /// project, then user settings. Display only; nothing is sent.
    nonisolated static func configuredDefaultMode(cwd: String) -> String? {
        let configDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        let files = [
            (cwd as NSString).appendingPathComponent(".claude/settings.local.json"),
            (cwd as NSString).appendingPathComponent(".claude/settings.json"),
            (configDir as NSString).appendingPathComponent("settings.json"),
        ]
        for f in files {
            guard let data = FileManager.default.contents(atPath: f),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let mode = (json["permissions"] as? [String: Any])?["defaultMode"] as? String else { continue }
            return mode
        }
        return nil
    }

    // MARK: Restoration

    /// A conversation restored from state.json: resumes its session if
    /// Claude Code still has the transcript (loaded now, resumed lazily
    /// when the agent starts).
    convenience init(restoring id: UUID, cwd: String, sessionID: String?, customTitle: String?) {
        let resumable = sessionID.flatMap { Activity.transcriptURL(for: $0) != nil ? $0 : nil }
        self.init(id: id, cwd: cwd, sessionID: resumable, customTitle: customTitle)
    }
}

#if DEBUG
extension ClaudeConversation {
    /// Debug: show the tab as working or idle without a turn (for
    /// screenshots of the sidebar's status).
    func debugSetWorking(_ on: Bool) {
        phase = on ? .working : .idle
        reportState()
    }

    /// Debug: a pending request with no agent behind it (for the
    /// sidebar's notifications), or clear them with `toolName` nil.
    func debugSetRequest(toolName: String?, input: [String: Any] = [:], title: String? = nil) {
        if let toolName {
            requests = [ClaudePermissionRequest(id: UUID().uuidString, toolName: toolName, input: input, toolUseID: nil,
                                                suggestions: [], decisionReason: nil, blockedPath: nil,
                                                title: title, description: nil)]
        } else {
            requests = []
        }
        reportState()
    }

    /// Debug: a made-up turn for the Activity tab, with no agent behind
    /// it. "working": a long turn with a shell command and a subagent
    /// running and a server in the background; "stopped": as after a
    /// crash; "idle": the made-up turn over.
    func debugFakeActivity(_ state: String) {
        let now = Date()
        switch state {
        case "working":
            items.append(ClaudeItem(kind: .user, text: "Migrate the sync queue to the new schema and run the tests."))
            let bash = ClaudeItem.tool(id: "debug-\(UUID().uuidString)", name: "Bash",
                                       input: ["command": "npm run test:integration -- --runInBand"], finalized: false)
            bash.started = now.addingTimeInterval(-134)
            let agent = ClaudeItem.tool(id: "debug-\(UUID().uuidString)", name: "Agent",
                                        input: ["description": "Audit callers of SyncQueue"], finalized: false)
            agent.started = now.addingTimeInterval(-48)
            let grep = ClaudeItem.tool(id: "debug-\(UUID().uuidString)", name: "Grep", input: ["pattern": "SyncQueue"], finalized: true)
            let read = ClaudeItem.tool(id: "debug-\(UUID().uuidString)", name: "Read",
                                       input: ["file_path": "\(cwd)/src/sync/queue.ts"], finalized: false)
            agent.children = [grep, read]
            items.append(contentsOf: [bash, agent])
            turnStarted = now.addingTimeInterval(-725)
            activity.reset()
            activity.messageUsage(3840)
            activity.heard()
            backgroundTasks = [BackgroundTask(id: "debug-1", description: "npm run dev", type: "local_bash",
                                              started: now.addingTimeInterval(-2460))]
            stopped = nil
            turnRunning = true
            setPhase(.working)
            debugFakeActivity("usage")
        case "usage":
            context = ContextUsage(totalTokens: 412_000, maxTokens: 1_000_000, percentage: 41.2, categories: [
                .init(name: "Messages", tokens: 380_000, kind: "used"),
                .init(name: "System tools", tokens: 18_000, kind: "used"),
                .init(name: "Skills", tokens: 6600, kind: "used"),
                .init(name: "System prompt", tokens: 4500, kind: "used"),
                .init(name: "Memory files", tokens: 598, kind: "used"),
            ])
            rateLimits = [RateLimit(type: "five_hour", status: "allowed", utilization: 0.34, resetsAt: now.addingTimeInterval(9000)),
                          RateLimit(type: "seven_day", status: "allowed_warning", utilization: 0.78, resetsAt: now.addingTimeInterval(300_000))]
            usage = Usage(costUSD: 4.82, inputTokens: 1_240_000, outputTokens: 48_000, cacheReadTokens: 9_800_000,
                          cacheWriteTokens: 610_000, turns: 14, apiDuration: 912)
        case "stopped":
            debugFakeActivity("idle")
            stopped = Stopped(date: now.addingTimeInterval(-95), status: 1)
        default:
            for item in items where item.kind == .tool && item.id.hasPrefix("debug-") {
                item.finalized = true
                item.children.forEach { $0.finalized = true }
            }
            backgroundTasks = []
            stopped = nil
            turnStarted = nil
            turnRunning = false
            setPhase(.idle)
        }
    }

    /// Debug: handle a message as if the SDK had sent it.
    func debugHandleSDK(_ m: [String: Any]) { handleSDK(m) }

    /// Debug: show Markdown as if Claude had replied with it.
    func debugAppendReply(_ markdown: String) {
        items.append(ClaudeItem(kind: .assistant, text: markdown))
    }

    /// Debug: a long session (`turns` × prompt, tool call, reply) in one go.
    func debugAppendLongSession(turns: Int) {
        var new: [ClaudeItem] = []
        for i in 1...turns {
            new.append(ClaudeItem(kind: .user, text: "Question \(i): how does part \(i) of the pipeline work?"))
            let tool = ClaudeItem.tool(id: "debug-\(UUID().uuidString)", name: "Read",
                                       input: ["file_path": "\(cwd)/src/part\(i).swift"], finalized: true)
            tool.result = "// part \(i)"
            new.append(tool)
            new.append(ClaudeItem(kind: .assistant, text: """
            Part **\(i)** reads the input, validates it with `validate()`, and passes it on:

            - It checks the schema first.
            - Then it normalizes dates.

            ```swift
            func part\(i)(_ input: Input) throws -> Output { try validate(input).normalized() }
            ```
            """))
        }
        items.append(contentsOf: new)
    }
}
#endif
