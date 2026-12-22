import AppKit
import SwiftUI

/// The composer's model button: the model and its reasoning level, and a
/// panel to change either.
struct ClaudeModelMenu: View {
    @ObservedObject var conversation: ClaudeConversation
    /// The names before the first start come from Settings.
    @ObservedObject private var defaults = DefaultModel.shared
    @State private var hovering = false
    @State private var isOpen = false
    @State private var anchor = ClaudePopUp<EmptyView>.MenuAnchorRef()

    var body: some View {
        let lit = hovering || isOpen
        Button(action: open) {
            ClaudeChip(icon: nil, title: conversation.modelName ?? "Model",
                       detail: conversation.shownEffort.map(DefaultModel.levelName), tint: nil, hovering: lit)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .background(ClaudePopUp<EmptyView>.MenuAnchor(ref: anchor))
        .animation(.easeOut(duration: 0.12), value: lit)
        .tooltip("Model and Reasoning", detail: "What this conversation uses.")
    }

    private func open() {
        guard let view = anchor.view else { return }
        if isOpen { PopoverMenu.shared.close(); return }
        isOpen = true
        let picker = ModelPickerModel(conversation: conversation)
        PopoverMenu.shared.show(from: view, onKey: picker.key, onClose: { isOpen = false }) { maxHeight in
            ModelPicker(picker: picker, conversation: conversation, maxHeight: maxHeight)
        }
    }
}

/// What's highlighted in the open picker, by the pointer or the keys.
@MainActor final class ModelPickerModel: ObservableObject {
    enum Spot: Hashable { case model(String), more, level(String) }

    let conversation: ClaudeConversation
    @Published var highlighted: Spot?
    /// The earlier models are listed too.
    @Published var showsOlder: Bool

    init(conversation: ClaudeConversation) {
        self.conversation = conversation
        showsOlder = conversation.modelOption?.older == true
    }

    var all: [ClaudeConversation.ModelOption] { conversation.models.isEmpty ? DefaultModel.shared.models : conversation.models }
    var models: [ClaudeConversation.ModelOption] { showsOlder ? all : all.filter { !$0.older } }
    var hidden: Int { all.count - models.count }
    var levels: [String] { conversation.modelOption?.levels ?? [] }

    private var modelSpots: [Spot] { models.map { .model($0.value) } + (hidden > 0 ? [.more] : []) }
    private var levelSpots: [Spot] { levels.map { .level($0) } }
    private var currentModel: Spot? { conversation.modelOption.map { .model($0.value) } }
    private var currentLevel: Spot? { conversation.shownEffort.map { .level($0) } }

    /// A choice applies at once and the picker stays open, for the other one.
    func choose(_ spot: Spot) {
        switch spot {
        case .model(let value): conversation.setModel(value)
        case .level(let level): conversation.setEffort(level)
        case .more:
            let first = all.first(where: \.older)
            showsOlder = true
            highlighted = first.map { .model($0.value) }
        }
    }

    /// ↑↓ in a column, ←→ between them, Return chooses and closes, ⌘1–9
    /// choose a model.
    func key(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if mods == .command, let n = event.charactersIgnoringModifiers.flatMap({ Int($0) }), n >= 1 {
            if models.indices.contains(n - 1) { choose(.model(models[n - 1].value)) } else { NSSound.beep() }
            return true
        }
        guard mods.isEmpty else { return false }
        switch event.keyCode {
        case 125: step(1)
        case 126: step(-1)
        case 123: highlighted = currentModel ?? modelSpots.first       // ←
        case 124:                                                      // →
            if !levels.isEmpty { highlighted = currentLevel ?? levelSpots.first }
        case 36, 76:
            if let highlighted {
                choose(highlighted)
                if highlighted == .more { return true }
            }
            PopoverMenu.shared.close()
        default: return false
        }
        return true
    }

    private func step(_ by: Int) {
        let spots = if case .level = highlighted { levelSpots } else { modelSpots }
        guard !spots.isEmpty else { return }
        guard let at = (highlighted ?? currentModel).flatMap({ spots.firstIndex(of: $0) }) else {
            highlighted = by > 0 ? spots.first : spots.last
            return
        }
        highlighted = spots[max(0, min(spots.count - 1, at + by))]
    }
}

/// Claude Code's models on the left, the current one's reasoning levels on
/// the right.
struct ModelPicker: View {
    @ObservedObject var picker: ModelPickerModel
    @ObservedObject var conversation: ClaudeConversation
    @ObservedObject private var defaults = DefaultModel.shared
    let maxHeight: CGFloat

    private static let modelRow: CGFloat = 46
    private static let modelsWidth: CGFloat = 364
    private static let levelsWidth: CGFloat = 180

    /// Set by the current models; the earlier ones scroll within it, so
    /// the panel never changes size under the pointer.
    private var height: CGFloat {
        let current = CGFloat(picker.all.filter { !$0.older }.count) * Self.modelRow
            + (picker.all.contains(where: \.older) ? Theme.Menu.rowHeight : 0)
        let levels = Theme.Menu.headerHeight + 5 * Theme.Menu.rowHeight
        return min(maxHeight, max(current, levels) + Theme.Menu.inset * 2)
    }

    var body: some View {
        HStack(spacing: 0) {
            modelColumn.frame(width: Self.modelsWidth)
            Rectangle().fill(Theme.Stroke.border).frame(width: 1)
            levelColumn.frame(width: Self.levelsWidth)
        }
        .frame(height: height)
    }

    private var modelColumn: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    if picker.all.isEmpty {
                        note("Loading models…")
                    }
                    ForEach(Array(picker.models.enumerated()), id: \.element.id) { i, m in
                        row(.model(m.value), title: m.name, subtitle: m.detail,
                            checked: m.value == conversation.modelOption?.value,
                            trailing: i < 9 ? "⌘\(i + 1)" : nil)
                            .frame(height: Self.modelRow)
                    }
                    if picker.hidden > 0 {
                        row(.more, title: "Show \(picker.hidden) more", quiet: true)
                            .frame(height: Theme.Menu.rowHeight)
                    }
                }
                .padding(Theme.Menu.inset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: picker.highlighted) { _, spot in
                if let spot { withAnimation(.easeOut(duration: 0.1)) { proxy.scrollTo(spot) } }
            }
            .onAppear {
                if let m = conversation.modelOption, m.older { proxy.scrollTo(ModelPickerModel.Spot.model(m.value), anchor: .center) }
            }
        }
    }

    private var levelColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Reasoning")
                .font(.toasty(Theme.Size.caption, .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, Theme.Menu.rowPadding - Theme.Space.xs)
                .frame(height: Theme.Menu.headerHeight)
            if picker.levels.isEmpty, !picker.all.isEmpty {
                note("This model has no reasoning levels.")
            }
            let own = conversation.modelOption.flatMap(defaults.defaultLevel)
            ForEach(picker.levels, id: \.self) { level in
                row(.level(level), title: DefaultModel.levelName(level), checked: level == conversation.shownEffort,
                    trailing: level == own ? "default" : nil)
                    .frame(height: Theme.Menu.rowHeight)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Menu.inset)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.toasty(Theme.Size.meta))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.Menu.rowPadding - Theme.Space.xs)
            .padding(.vertical, Theme.Space.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// As a menu's row (`PopoverMenu`): the check, the title, a quiet end.
    private func row(_ spot: ModelPickerModel.Spot, title: String, subtitle: String = "", checked: Bool = false,
                     quiet: Bool = false, trailing: String? = nil) -> some View {
        let highlighted = picker.highlighted == spot
        return HStack(spacing: Theme.Space.s) {
            Image(systemName: "checkmark").font(.toasty(Theme.Size.meta, .semibold))
                .foregroundStyle(highlighted ? AnyShapeStyle(.primary) : AnyShapeStyle(Theme.headingBlue))
                .opacity(checked ? 1 : 0)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.toasty(Theme.Size.body, .medium))
                    .foregroundStyle(quiet ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if let trailing {
                Text(trailing).font(.toasty(Theme.Size.caption)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, Theme.Menu.rowPadding - Theme.Space.xs)
        .frame(maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
            .fill(highlighted ? Theme.Fill.accent : Color.clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { picker.highlighted = spot } else if picker.highlighted == spot { picker.highlighted = nil }
        }
        .onTapGesture { picker.choose(spot) }
        .id(spot)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(checked ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { picker.choose(spot) }
    }
}
