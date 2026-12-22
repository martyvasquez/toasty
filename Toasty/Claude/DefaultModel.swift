import SwiftUI

/// Settings ▸ General ▸ Default model and Default reasoning: what
/// conversations start with.
/// Claude Code picks its own default (and changes it between releases)
/// unless one of its other models is chosen here.
///
/// The choices are Claude Code's own list (what /model offers), kept from
/// the last conversation that received it. A chosen model that leaves the
/// list goes back to Claude Code's default, and the user is told.
@MainActor
final class DefaultModel: ObservableObject {
    static let shared = DefaultModel()

    /// Claude Code's default, as its model list names it.
    static let claudeCode = "default"

    private static let key = "DefaultModel"
    private static let listKey = "DefaultModelChoices"
    private static let removedKey = "DefaultModelRemoved"
    private static let startedKey = "DefaultModelClaudeCodeStarted"
    private static let effortKey = "DefaultEffort"
    private static let levelsKey = "DefaultEffortByModel"

    @Published var value: String {
        didSet {
            guard value != oldValue else { return }
            UserDefaults.standard.set(value, forKey: Self.key)
            removed = nil
        }
    }

    /// The reasoning level to start with; `claudeCode` leaves it to Claude
    /// Code (each model's own, or what /effort saved for it).
    @Published var effort: String {
        didSet {
            guard effort != oldValue else { return }
            UserDefaults.standard.set(effort, forKey: Self.effortKey)
        }
    }

    /// The level each model starts on by itself, learned as conversations
    /// start: Claude Code's list doesn't say.
    @Published private var defaultLevels: [String: String]

    /// Claude Code's models, as last reported.
    @Published private(set) var models: [ClaudeConversation.ModelOption]

    /// The model that was chosen here until Claude Code stopped offering it
    /// (shown in Settings until another choice is made).
    @Published private(set) var removed: String? {
        didSet { UserDefaults.standard.set(removed, forKey: Self.removedKey) }
    }

    private init() {
        let defaults = UserDefaults.standard
        value = defaults.string(forKey: Self.key) ?? Self.claudeCode
        models = (defaults.array(forKey: Self.listKey) as? [[String: String]] ?? []).compactMap { m in
            guard let value = m["value"] else { return nil }
            return .init(value: value, name: m["name"] ?? value, detail: m["detail"] ?? "",
                         resolved: m["resolved"] ?? "",
                         levels: (m["levels"] ?? "").split(separator: ",").map(String.init),
                         older: m["older"] != nil)
        }
        effort = defaults.string(forKey: Self.effortKey) ?? Self.claudeCode
        defaultLevels = defaults.dictionary(forKey: Self.levelsKey) as? [String: String] ?? [:]
        removed = defaults.string(forKey: Self.removedKey)
        claudeCodeStarted = defaults.string(forKey: Self.startedKey)
    }

    /// The model Claude Code's default actually started a new session on,
    /// last time (its `init`): its model list can describe its default as
    /// one model ("Opus 5.5 · …") while sessions start on another (Fable).
    @Published private(set) var claudeCodeStarted: String? {
        didSet { UserDefaults.standard.set(claudeCodeStarted, forKey: Self.startedKey) }
    }

    /// From a new session's `init`. Every session starts on Claude Code's
    /// default (a model chosen here is switched to after), so this is
    /// what "Claude Code Default" means right now.
    func noteClaudeCodeStarted(_ model: String) {
        guard !model.isEmpty, model != claudeCodeStarted else { return }
        claudeCodeStarted = model
    }

    /// The model to start a conversation with; nil leaves it to Claude Code.
    var startModel: String? { value == Self.claudeCode ? nil : value }

    /// The level to start a conversation with; nil leaves it to Claude Code.
    var startEffort: String? { effort == Self.claudeCode ? nil : effort }

    func noteDefaultLevel(_ level: String, of model: String) {
        guard defaultLevels[model] != level else { return }
        defaultLevels[model] = level
        UserDefaults.standard.set(defaultLevels, forKey: Self.levelsKey)
    }

    func defaultLevel(of model: ClaudeConversation.ModelOption) -> String? {
        if model.value == Self.claudeCode, let started = claudeCodeStarted, let level = defaultLevels[started] { return level }
        return defaultLevels[model.resolved] ?? defaultLevels[model.value]
    }

    /// The levels the chosen model has, for Settings.
    var levels: [String] { models.first { $0.value == value }?.levels ?? [] }

    /// "Extra high" for "xhigh"; a level newer than Toasty, by its own name.
    static func levelName(_ level: String) -> String {
        level == "xhigh" ? "Extra high" : level.prefix(1).uppercased() + level.dropFirst()
    }

    /// The models to choose from, besides Claude Code's default.
    var choices: [ClaudeConversation.ModelOption] { models.filter { $0.value != Self.claudeCode } }

    /// What Claude Code's default is right now ("Fable 5.2"), if known:
    /// the model it last started a session on; before any has started, what
    /// its default entry names first ("Opus 5.5 · Best for …").
    var claudeCodeModelName: String? {
        if let started = claudeCodeStarted { return name(of: started) }
        return models.first { $0.value == Self.claudeCode }
            .flatMap { $0.detail.components(separatedBy: " · ").first }
            .flatMap { $0.isEmpty ? nil : $0 }
    }

    func name(of value: String) -> String {
        models.first { $0.value == value }?.name ?? ClaudeConversation.prettyModel(value)
    }

    /// Claude Code's list, from a conversation that just received it. If
    /// the chosen model isn't offered anymore, the setting goes back to
    /// Claude Code's default and the user is told (once: the next
    /// conversation finds the setting already changed).
    func update(_ list: [ClaudeConversation.ModelOption]) {
        guard !list.isEmpty else { return }
        let chosen = value
        let chosenName = name(of: chosen)
        if list != models {
            models = list
            UserDefaults.standard.set(list.map { m in
                var d = ["value": m.value, "name": m.name, "detail": m.detail, "resolved": m.resolved,
                         "levels": m.levels.joined(separator: ",")]
                if m.older { d["older"] = "1" }
                return d
            }, forKey: Self.listKey)
        }
        // Still offered under the same name counts: Claude Code lists a
        // model by its alias ("fable") or its full id depending on the session.
        guard chosen != Self.claudeCode,
              !list.contains(where: { $0.value == chosen || $0.name == chosenName }) else { return }
        value = Self.claudeCode
        removed = chosenName
        Activity.shared.announce(
            title: "\(chosenName) is no longer available",
            body: "Your default model is back to Claude Code's default\(claudeCodeModelName.map { " (\($0))" } ?? "").",
            action: { SettingsWindowController.shared.show(pane: "general") })
    }
}

/// Settings ▸ General.
struct GeneralSettingsView: View {
    @ObservedObject private var settings = DefaultModel.shared

    var body: some View {
        Form {
            Section {
                Picker("Default model", selection: $settings.value) {
                    Text(settings.claudeCodeModelName.map { "Claude Code Default (\($0))" } ?? "Claude Code Default")
                        .tag(DefaultModel.claudeCode)
                    if !settings.choices.isEmpty {
                        Divider()
                        ForEach(settings.choices) { Text($0.name).tag($0.value) }
                    }
                }
                Picker("Default reasoning", selection: $settings.effort) {
                    Text("Claude Code Default").tag(DefaultModel.claudeCode)
                    // The chosen level stays listed on a model without it
                    // (which then runs at the nearest it has).
                    let levels = settings.levels + (settings.startEffort.map { settings.levels.contains($0) ? [] : [$0] } ?? [])
                    if !levels.isEmpty {
                        Divider()
                        ForEach(levels, id: \.self) { Text(DefaultModel.levelName($0)).tag($0) }
                    }
                }
                .disabled(settings.levels.isEmpty)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if let removed = settings.removed {
                        Text("\(removed) is no longer available in Claude Code, so this went back to Claude Code's default.")
                            .foregroundStyle(.orange)
                    }
                    Text("What conversations start with; you can change both in any of them. Claude Code's defaults change as it does. Higher reasoning takes longer and uses more of your plan.")
                    if settings.models.isEmpty {
                        Text("Claude Code's models appear here once a conversation has started.")
                    }
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            AppearanceAndSoundSection()
            TypingSettingsSection()
            EditorSettingsSection()
            CommandLineSettingsSection()
            WidgetSettingsSection()
            if Updater.isAvailable { UpdateSettingsSection() }
        }
        .formStyle(.grouped)
        // An editor installed or removed since (the Editor section shows
        // with two or more).
        .onAppear { ExternalEditor.shared.refresh() }
        .frame(width: 600, height: 172 + (settings.removed != nil ? 28 : 0) + (settings.models.isEmpty ? 24 : 0)
            + AppearanceAndSoundSection.height
            + TypingSettingsSection.height
            + (EditorSettingsSection.shows ? EditorSettingsSection.height : 0)
            + CommandLineSettingsSection.height
            + WidgetSettingsSection.height
            + (Updater.isAvailable ? UpdateSettingsSection.height : 0))
    }
}

/// What Return does where you write to Claude: the composer, a quote's
/// comment, a teed-up prompt, a comment in the browser or on a file.
struct TypingSettingsSection: View {
    @AppStorage(ReturnKey.defaultsKey) private var returnKey = ReturnKey.sends

    /// The section's height in the General pane.
    static let height: CGFloat = 124

    var body: some View {
        Section {
            Picker("Return key", selection: $returnKey) {
                ForEach(ReturnKey.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Typing")
        } footer: {
            Text((returnKey == .sends
                  ? "Shift-Return starts a new line. Command-Return also sends."
                  : "Command-Return sends. Shift-Return also starts a new line.")
                 + " The same keys work in comments on quotes, files and the browser, and in teed-up prompts.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
