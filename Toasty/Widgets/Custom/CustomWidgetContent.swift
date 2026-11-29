import AppKit
import SwiftUI

// MARK: - In the column

/// A custom widget in the column (or the gallery's preview): its runner's
/// latest view, started when it comes on screen and stopped when it goes.
struct CustomWidgetContent: View {
    @ObservedObject var workspace: Workspace
    let item: WidgetItem
    @Environment(\.widgetPreview) private var preview
    @ObservedObject private var widgets = CustomWidgets.shared

    var body: some View {
        let host = CustomWidgetHost.shared
        let runner = preview
            ? host.previewRunner(widgetID: item.custom ?? "", preset: item.preset ?? .medium, in: workspace)
            : host.runner(for: item, in: workspace)
        CustomWidgetRunnerView(runner: runner, item: item, workspace: workspace)
            .id(runner.instance)
    }
}

private struct CustomWidgetRunnerView: View {
    @ObservedObject var runner: CustomWidgetRunner
    let item: WidgetItem
    @ObservedObject var workspace: Workspace
    @State private var measured: CGFloat?

    var body: some View {
        CustomWidgetTile(definition: runner.definition, widgetID: runner.widgetID, output: runner.output,
                         problem: runner.problem, halted: runner.halted, retry: { runner.retry() },
                         perform: { runner.perform($0, value: $1) },
                         fitReport: item.fits ? { measured = $0 } : nil)
            .reportsFit(item.fits ? measured.map { min(WidgetGrid.headerHeight + $0, WidgetGrid.height(item.units)) }
                                  ?? (runner.output == nil ? WidgetSize(span: item.span, units: item.units).fitMessage : nil) : nil,
                        workspace: workspace.id)
            .onAppear {
                runner.update(item: item, workspace: workspace)
                CustomWidgetHost.shared.appeared(runner, item: item, workspace: workspace)
            }
            .onDisappear { CustomWidgetHost.shared.disappeared(runner) }
            .onChange(of: item) { _, new in runner.update(item: new, workspace: workspace) }
    }
}

// MARK: - Options

/// The options a widget's manifest declares, in the popover beside it.
struct CustomWidgetOptionsView: View {
    let item: WidgetItem
    let set: (String, JSONValue) -> Void

    var body: some View {
        let options = item.customDefinition?.manifest?.options ?? []
        WidgetOptionsForm(title: "\(item.title) Options") {
            Grid(alignment: .leading, horizontalSpacing: Theme.Space.m, verticalSpacing: Theme.Space.s) {
                ForEach(options) { o in
                    GridRow {
                        WidgetOptionLabel(o.label)
                        OptionField(item: item, option: o, set: set)
                    }
                }
            }
        }
    }

    private struct OptionField: View {
        let item: WidgetItem
        let option: CustomWidgetManifest.Option
        let set: (String, JSONValue) -> Void
        @State private var text = ""
        @State private var loaded = false

        private var value: JSONValue { item.customOptions[option.id] ?? option.defaultValue }

        var body: some View {
            Group {
                switch option.kind {
                case .toggle:
                    Toggle(option.label, isOn: Binding(get: { value.bool ?? false }, set: { set(option.id, .bool($0)) }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                case .choice:
                    let current = value.string ?? option.choices.first ?? ""
                    if option.choices.count <= 3 {
                        Picker(option.label, selection: Binding(get: { current }, set: { set(option.id, .string($0)) })) {
                            ForEach(option.choices, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    } else {
                        Picker(option.label, selection: Binding(get: { current }, set: { set(option.id, .string($0)) })) {
                            ForEach(option.choices, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                    }
                case .secret:
                    SecureField(option.placeholder ?? "", text: $text)
                        .textFieldStyle(.roundedBorder).frame(width: 180)
                        .onSubmit { save() }
                        .onDisappear { save() }
                case .text, .number:
                    TextField(option.placeholder ?? "", text: $text)
                        .textFieldStyle(.roundedBorder).frame(width: 180)
                        .onSubmit { save() }
                        .onDisappear { save() }
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                switch option.kind {
                case .secret: text = CustomWidgetSecrets.get(item.custom ?? "", item.id, option.id) ?? ""
                case .number: if case .number(let n) = value { text = n == n.rounded() ? "\(Int(n))" : "\(n)" }
                default: text = value.string ?? ""
                }
            }
        }

        private func save() {
            switch option.kind {
            case .secret:
                CustomWidgetSecrets.set(text, item.custom ?? "", item.id, option.id)
                // A changed secret takes effect on the next run.
                set("_secret." + option.id, .string(UUID().uuidString))
            case .number:
                if let n = Double(text.trimmingCharacters(in: .whitespaces)) { set(option.id, .number(n)) }
            default:
                if value.string != text { set(option.id, .string(text)) }
            }
        }
    }
}

// MARK: - Its menu while editing

/// Run Now, Reload, the log, the folder, and whether it may use the internet.
struct CustomWidgetMenu: View {
    let item: WidgetItem
    let workspace: Workspace
    @ObservedObject private var permissions = CustomWidgetPermissions.shared

    var body: some View {
        let id = item.custom ?? ""
        let runner = CustomWidgetHost.shared.runner(for: item, in: workspace)
        Button("Run Now") { runner.runNow() }
        Button("Reload") { CustomWidgets.shared.reload(id) }
        Button("Show Log") {
            let url = CustomWidgetLog.url(id)
            if !FileManager.default.fileExists(atPath: url.path) { CustomWidgetLog.write(id, "note", "Log started") }
            NSWorkspace.shared.open(url)
        }
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([CustomWidgets.folder.appendingPathComponent(id)])
        }
        if item.customDefinition?.manifest?.internet == true {
            Toggle("Allow Internet Access", isOn: Binding(get: { permissions.allowed(id) == true },
                                                         set: { permissions.set(id, allowed: $0) }))
        }
    }
}

// MARK: - Making one with Claude

enum CustomWidgetStarter {
    /// Opens the Widgets folder as a workspace with a conversation ready to
    /// write a widget (the toasty-widget skill teaches Claude how).
    @MainActor static func newWithClaude() {
        CustomWidgetSetup.install()
        let store = WorkspaceStore.shared
        store.galleryOpen = false
        store.editingWidgets = false
        store.openFolder(CustomWidgets.folder.path)
        DispatchQueue.main.async {
            guard let w = store.active else { return }
            let c = w.selected ?? w.newConversation()
            if c.draft.isEmpty { c.draft = "Make a Toasty widget that " }
            c.focusComposer()
        }
    }
}
