import AppKit
import SwiftUI

private struct PreviewKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Drawn as a preview (the gallery): no live terminal, no controls.
    var widgetPreview: Bool {
        get { self[PreviewKey.self] }
        set { self[PreviewKey.self] = newValue }
    }
}

/// Over the conversation while the gallery is open: the page dimmed, and
/// the Add Widget panel.
struct WidgetGalleryOverlay: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var layout: WindowLayout

    var body: some View {
        ZStack(alignment: .top) {
            if store.galleryOpen, let w = store.active {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { store.galleryOpen = false }
                    .transition(.opacity)
                WidgetGallery(store: store, workspace: w)
                    .padding(.top, WidgetGrid.margin)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.horizontal, Theme.Space.xl)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        // Under the tab row, as the widgets are.
        .padding(.top, layout.buttonsMidY > 0 ? layout.buttonsMidY * 2 : 52)
        .animation(.easeOut(duration: 0.16), value: store.galleryOpen)
    }
}

private struct WidgetGallery: View {
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var workspace: Workspace
    @ObservedObject private var model = WidgetGalleryModel.shared
    @ObservedObject private var custom = CustomWidgets.shared

    var body: some View {
        let space = store.space(for: workspace)
        let layout = WidgetLayout(widgets: space?.widgets ?? [])
        let target = model.target(in: layout)
        VStack(spacing: 0) {
            header
            Rectangle().fill(Theme.Stroke.barDivider).frame(height: 1)
            HStack(spacing: 0) {
                kinds
                Rectangle().fill(Theme.Stroke.barDivider).frame(width: 1)
                preview
            }
            Rectangle().fill(Theme.Stroke.barDivider).frame(height: 1)
            footer(target: target, space: space)
        }
        .frame(maxWidth: 660)
        .frame(height: 600)
        .background(WidgetShellBackground())
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
        .onExitCommand { store.galleryOpen = false }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text("Add Widget").font(.toasty(Theme.Size.title, .semibold))
            Spacer()
            BarIconButton(symbol: "xmark", tooltip: Tooltip(title: "Close", shortcut: "esc"),
                          size: CGSize(width: 28, height: 28)) { store.galleryOpen = false }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.leading, Theme.Space.l + Theme.Space.xs)
        .padding(.trailing, Theme.Space.m)
        .frame(height: 56)
    }

    private var kinds: some View {
        VStack(spacing: 0) {
        ScrollViewReader { proxy in
        ScrollView(.vertical) {
            VStack(spacing: Theme.Space.xxs) {
                ForEach(WidgetKind.gallery) { kind in
                    KindRow(symbol: kind.symbol, title: kind.title, subtitle: kind.subtitle, selected: model.kind == kind) {
                        model.kind = kind
                        model.custom = nil
                        model.placed = nil
                    }
                }
                yourWidgets
            }
            .padding(Theme.Space.s)
        }
        .scrollIndicators(.never)
        .onAppear {
            // One of yours chosen (from its menu, or the debug channel): show it.
            if model.kind == .custom, let id = model.custom { proxy.scrollTo("custom-" + id, anchor: .center) }
        }
        }
        Rectangle().fill(Theme.Stroke.barDivider).frame(height: 1)
        yourWidgetsBar
        }
        .frame(width: 252)
    }

    /// Under the list, as a Mac list keeps its buttons: make a widget (a
    /// conversation with Claude in the Widgets folder), or open the folder.
    private var yourWidgetsBar: some View {
        HStack(spacing: Theme.Space.s) {
            GalleryTextButton(symbol: "plus", title: "New Widget…",
                              tooltip: Tooltip(title: "New Widget", detail: "Describe it to Claude, and Claude writes it.")) {
                CustomWidgetStarter.newWithClaude()
            }
            Spacer(minLength: 0)
            BarIconButton(symbol: "folder", tooltip: Tooltip(title: "Open Widgets Folder"),
                          size: CGSize(width: 28, height: 28)) {
                try? FileManager.default.createDirectory(at: CustomWidgets.folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(CustomWidgets.folder)
            }
        }
        .padding(.leading, Theme.Space.s)
        .padding(.trailing, Theme.Space.s + Theme.Space.xxs)
        .frame(height: 44)
    }

    /// The widgets in the Widgets folder.
    @ViewBuilder private var yourWidgets: some View {
        Text("Your Widgets")
            .font(.toasty(Theme.Size.meta, .medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .padding(.top, Theme.Space.m)
            .padding(.bottom, Theme.Space.xxs)
        ForEach(custom.definitions) { d in
            KindRow(symbol: d.symbol, icon: d.iconImage, title: d.name,
                    subtitle: d.problem ?? d.manifest?.description ?? "Made by you", warns: d.problem != nil,
                    selected: model.kind == .custom && model.custom == d.id) {
                model.kind = .custom
                model.custom = d.id
                model.placed = nil
            }
            .id("custom-" + d.id)
        }
        if custom.definitions.isEmpty {
            Text("No user-made widgets.")
                .font(.toasty(Theme.Size.meta))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                .padding(.vertical, Theme.Space.xs + Theme.Space.xxs)
        }
    }

    private var preview: some View {
        let preset = model.effectivePreset
        var item = WidgetItem(kind: model.kind, span: preset.span, units: preset.units)
        item.custom = model.kind == .custom ? model.custom : nil
        return VStack(spacing: Theme.Space.l) {
            SizePicker(presets: model.presets, selection: Binding(get: { preset }, set: {
                model.preset = $0
                model.placed = nil
            }))
            .padding(.top, Theme.Space.l)
            Spacer(minLength: 0)
            WidgetContent(workspace: workspace, item: item, units: item.units)
                .environment(\.widget, WidgetContext(item: item, units: item.units))
                .environment(\.widgetPreview, true)
                .allowsHitTesting(false)
                .frame(width: WidgetGrid.width(span: item.span), height: WidgetGrid.height(item.units), alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
                .background(WidgetShellBackground())
                .id("\(model.kind.rawValue)-\(model.custom ?? "")-\(preset.rawValue)")
                .transition(.opacity)
            Text(preset.purpose)
                .font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .animation(Theme.Widget.crossfade, value: "\(model.kind.rawValue)-\(preset.rawValue)")
    }

    private func footer(target: WidgetItem?, space: WidgetSpace?) -> some View {
        HStack(spacing: Theme.Space.m) {
            Text(target != nil ? "Fits the free space. Drag the blue outline in the column to place it elsewhere."
                               : "No room for \(model.effectivePreset.title). Make Terminal shorter, or remove a widget.")
                .font(.toasty(Theme.Size.meta))
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: Theme.Space.s)
            Button("Add Widget") {
                guard let target, let space else { return }
                if target.kind == .custom { CustomWidgetHost.shared.added.insert(target.id) }
                withAnimation(Theme.Widget.settle) {
                    store.setWidgets(space.widgets + [target], in: space.id)
                    store.galleryOpen = false
                }
            }
            .buttonStyle(WidgetButtonStyle(prominent: true))
            .keyboardShortcut(.defaultAction)
            .disabled(target == nil)
        }
        .padding(.horizontal, Theme.Space.l + Theme.Space.xs)
        .frame(height: 60)
    }
}

private struct KindRow: View {
    let symbol: String
    var icon: NSImage?
    let title: String
    let subtitle: String
    var warns = false
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.m) {
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable().scaledToFit().frame(width: 18, height: 18)
                    } else {
                        Image(systemName: symbol)
                            .font(.toasty(Theme.Size.control))
                            .foregroundStyle(.secondary)
                    }
                }
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).fill(Theme.Fill.subtle))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                        .strokeBorder(Theme.Stroke.border, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.toasty(Theme.Size.control, .medium)).foregroundStyle(.primary)
                    Text(subtitle).font(.toasty(Theme.Size.meta))
                        .foregroundStyle(warns ? AnyShapeStyle(StatusColor.needsInput) : AnyShapeStyle(.secondary)).lineLimit(1)
                        .help(subtitle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
            .frame(height: 52)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
                .fill(selected ? Theme.Fill.selected : hovering ? Theme.Fill.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// A quiet text button with a glyph (the gallery's New Widget…): a fill
/// under the pointer, like the bar's icon buttons.
private struct GalleryTextButton: View {
    let symbol: String
    let title: String
    let tooltip: Tooltip
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.xs + Theme.Space.xxs) {
                Image(systemName: symbol).font(.toasty(Theme.Glyph.small + 2, .semibold))
                Text(title).font(.toasty(Theme.Size.control))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, Theme.Space.s)
            .frame(height: Theme.Control.height)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                .fill(hovering ? Theme.Fill.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .tooltip(tooltip)
    }
}

/// Small · Slim · Medium · Large, as the tab bar's capsules in a quiet track.
private struct SizePicker: View {
    let presets: [WidgetPreset]
    @Binding var selection: WidgetPreset

    var body: some View {
        HStack(spacing: 2) {
            ForEach(presets) { p in
                Button { selection = p } label: {
                    Text(p.title)
                        .font(.toasty(Theme.Size.meta, selection == p ? .medium : .regular))
                        .foregroundStyle(selection == p ? .primary : .secondary)
                        .padding(.horizontal, Theme.Space.m)
                        .frame(height: 24)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous)
                            .fill(selection == p ? Theme.Surface.page : Color.clear)
                            .liftShadow(selection == p))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous).fill(Theme.Fill.subtle))
    }
}

private extension View {
    @ViewBuilder func liftShadow(_ on: Bool) -> some View {
        if on { liftShadow() } else { self }
    }
}

/// The gallery's host over the conversation: takes clicks only while it's
/// open, so the conversation below gets them otherwise.
final class GalleryHostingView: NSHostingView<WidgetGalleryOverlay> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard WorkspaceStore.shared.galleryOpen else { return nil }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
