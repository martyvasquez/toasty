import AppKit
import SwiftUI

/// A tooltip that explains a control, as Things does: a bold title, its
/// shortcut on the right, and one line about it. Shown in its own small
/// panel (system tooltips can't have structure), always after the same
/// short rest on the control: every tooltip in the app, the same way.
struct Tooltip: Equatable {
    var title: String
    var shortcut: String? = nil
    var detail: String? = nil
    /// Its text is content shown in full (a prompt, a path, a title), not
    /// a control's name: regular weight, not bold.
    var plain = false
}

/// Where a tooltip shows: above its control (below when there's no room),
/// or beside it, vertically centered (for controls at a window's edge, as
/// the sidebars' handles).
enum TooltipPlacement {
    case above, trailing, leading
}

extension View {
    /// Shows `tooltip` while the pointer rests on this view. It replaces
    /// `.help`; VoiceOver reads the title and detail as the help text.
    func tooltip(_ tooltip: Tooltip, placement: TooltipPlacement = .above) -> some View {
        modifier(TooltipModifier(tooltip: tooltip, placement: placement))
    }

    /// Shows `tooltip` while the pointer rests on this view, placed against
    /// another view (marked with `tooltipAnchor`), as a handle's tall
    /// hover strip shows its label beside its small pill.
    func tooltip(_ tooltip: Tooltip, placement: TooltipPlacement, at anchor: TooltipAnchor) -> some View {
        modifier(TooltipModifier(tooltip: tooltip, placement: placement, external: anchor))
    }

    /// Marks this view as where a tooltip is placed (see `tooltip(_:placement:at:)`).
    func tooltipAnchor(_ anchor: TooltipAnchor) -> some View {
        background(TooltipAnchorView(anchor: anchor))
    }

    func tooltip(_ title: String, shortcut: String? = nil, detail: String? = nil) -> some View {
        self.tooltip(Tooltip(title: title, shortcut: shortcut, detail: detail))
    }

    /// A tooltip of content shown in full (a prompt's text, a path, a
    /// title), in regular weight: the same panel and timing as the others.
    func tooltipText(_ text: String) -> some View {
        self.tooltip(Tooltip(title: text, plain: true))
    }
}

private struct TooltipModifier: ViewModifier {
    let tooltip: Tooltip
    var placement: TooltipPlacement = .above
    /// Placed against this instead of the view itself.
    var external: TooltipAnchor? = nil
    @State private var own = TooltipAnchor()

    private var anchor: TooltipAnchor { external ?? own }

    func body(content: Content) -> some View {
        content
            .background { if external == nil { TooltipAnchorView(anchor: own) } }
            .onHover { inside in
                if inside { TooltipController.shared.hover(tooltip, over: anchor, placement: placement) }
                else { TooltipController.shared.leave(anchor) }
            }
            .accessibilityHint([tooltip.title, tooltip.detail].compactMap { $0 }.joined(separator: ". "))
            .onDisappear { TooltipController.shared.leave(anchor) }
    }
}

/// The view a tooltip points at (found through an AppKit view placed
/// behind it, for its frame on screen).
@MainActor final class TooltipAnchor {
    weak var view: NSView?

    var screenRect: NSRect? {
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

private struct TooltipAnchorView: NSViewRepresentable {
    let anchor: TooltipAnchor
    func makeNSView(context: Context) -> NSView {
        let v = Passthrough()
        anchor.view = v
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) { anchor.view = nsView }

    /// Only marks where the control is: clicks go through it to the
    /// control (it can sit inside a button's label, as the handles' do).
    private final class Passthrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

@MainActor final class TooltipController {
    static let shared = TooltipController()

    /// Resting this long on a control shows its tooltip, always (no
    /// shortcut for the next one: every tooltip behaves the same).
    private let delay: TimeInterval = 0.6

    private var panel: NSPanel?
    private var host: NSHostingView<TooltipView>?
    private var pending: DispatchWorkItem?
    private weak var current: TooltipAnchor?

    /// A click or a key press anywhere is an answer: the tooltip (or one
    /// about to show) gets out of the way, and the event goes on where it
    /// was aimed. Watched here, not with a gesture on the control, which
    /// would take clicks from rows and buttons around it.
    private var dismissMonitor: Any?

    func hover(_ tooltip: Tooltip, over anchor: TooltipAnchor, placement: TooltipPlacement = .above) {
        if dismissMonitor == nil {
            dismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
                MainActor.assumeIsolated { TooltipController.shared.dismiss() }
                return event
            }
        }
        pending?.cancel()
        current = anchor
        // Moving to another control: the one showing goes, and the next
        // waits its turn like any other.
        hide()
        let work = DispatchWorkItem { [weak self, weak anchor] in
            guard let self, let anchor, self.current === anchor else { return }
            self.show(tooltip, at: anchor, placement: placement)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Hides whatever tooltip is up (a menu is opening over it).
    func dismiss() {
        pending?.cancel()
        current = nil
        hide()
    }

    func leave(_ anchor: TooltipAnchor) {
        guard current === anchor else { return }
        pending?.cancel()
        current = nil
        hide()
    }

    private func hide() {
        guard let panel, panel.isVisible else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    private func show(_ tooltip: Tooltip, at anchor: TooltipAnchor, placement: TooltipPlacement) {
        guard let rect = anchor.screenRect, let window = anchor.view?.window else { return }
        let panel = self.panel ?? makePanel()
        let view = TooltipView(tooltip: tooltip)
        if let host { host.rootView = view } else {
            let h = NSHostingView(rootView: view)
            panel.contentView = h
            host = h
        }
        panel.appearance = window.effectiveAppearance
        let size = host!.fittingSize
        // Above the control, centered on it; below when there's no room
        // above in the window (a control near the top). Kept inside the
        // window's edges.
        let gap: CGFloat = 6 - TooltipView.shadowRoom
        var origin = NSPoint(x: rect.midX - size.width / 2, y: rect.maxY + gap)
        switch placement {
        case .above:
            if origin.y + size.height - TooltipView.shadowRoom > window.frame.maxY - 28 {
                origin.y = rect.minY - gap - size.height
            }
        case .trailing:
            origin = NSPoint(x: rect.maxX + gap, y: rect.midY - size.height / 2)
        case .leading:
            origin = NSPoint(x: rect.minX - gap - size.width, y: rect.midY - size.height / 2)
        }
        let margin: CGFloat = 8 - TooltipView.shadowRoom
        origin.x = min(max(origin.x, window.frame.minX + margin), window.frame.maxX - margin - size.width)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.alphaValue = 0
        panel.orderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = true
        p.collectionBehavior = [.transient, .ignoresCycle]
        panel = p
        return p
    }
}

struct TooltipView: View {
    let tooltip: Tooltip
    /// Transparent room around the box for its shadow.
    static let shadowRoom: CGFloat = 14

    /// The text column's width: as wide as the title row or the detail
    /// needs, up to the maximum (then the detail wraps). Measured here so
    /// the panel's size matches how the text wraps.
    static func textWidth(_ t: Tooltip) -> CGFloat {
        func width(_ s: String, _ weight: NSFont.Weight) -> CGFloat {
            ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: Theme.Size.control, weight: weight)]).width)
        }
        var row = width(t.title, t.plain ? .regular : .bold)
        if let k = t.shortcut { row += Theme.Space.l + width(k, .semibold) }
        let detail = t.detail.map { width($0, .regular) } ?? 0
        // Content (a path, a prompt) gets more room before it wraps.
        return min(t.plain ? Theme.Tooltip.maxTextWidth * 1.5 : Theme.Tooltip.maxTextWidth, max(row, detail))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs + Theme.Space.xxs) {
            // One gap between the title and its shortcut, as textWidth
            // measures (an HStack's spacing would put one on each side of
            // the spacer, and a title without a detail line to widen the
            // box would wrap, a word broken over two lines).
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(tooltip.title)
                    .font(.toasty(Theme.Size.control, tooltip.plain ? .regular : .bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let shortcut = tooltip.shortcut {
                    Spacer(minLength: Theme.Space.l)
                    Text(shortcut)
                        .font(.toasty(Theme.Size.control, .semibold))
                        .foregroundStyle(Color.primary.opacity(Theme.Tooltip.secondaryOpacity))
                        .fixedSize()
                } else {
                    Spacer(minLength: 0)
                }
            }
            if let detail = tooltip.detail {
                Text(detail)
                    .font(.toasty(Theme.Size.control))
                    .foregroundStyle(Color.primary.opacity(Theme.Tooltip.secondaryOpacity))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: Self.textWidth(tooltip), alignment: .leading)
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s + Theme.Space.xxs)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .fill(Theme.Tooltip.background))
        // A light inner edge and a dark outer hairline, like a popover.
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .strokeBorder(Theme.Tooltip.innerBorder, lineWidth: 1))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
            .stroke(Theme.Tooltip.outerBorder, lineWidth: 0.5))
        .popoverShadow()
        .padding(Self.shadowRoom)
    }
}
