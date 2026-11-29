import AppKit
import Charts
import SwiftUI

// MARK: - What a script prints

/// A script's answer: the view to draw, and what to keep.
struct CustomWidgetOutput {
    var view: CWNode?
    var state: JSONValue?
    var badge: String?
    /// Changes with every new answer, for animating from one to the next.
    var version = UUID()

    struct Problem: Error, CustomStringConvertible {
        let description: String
    }

    static func parse(_ data: Data) throws -> CustomWidgetOutput {
        let root: Any
        do { root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) } catch {
            let text = String(decoding: data.prefix(120), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(description: "Not valid JSON (\(CustomWidgetManifest.jsonError(error))): \(text)")
        }
        guard let o = root as? [String: Any] else { throw Problem(description: "The output must be a JSON object, such as {\"view\": …}") }
        var out = CustomWidgetOutput()
        if let v = o["view"] {
            out.view = try CWNode.parse(v, path: "view")
        } else if let v = o["value"] {
            // The shortcut: a view holding just a value.
            out.view = try CWNode.parse(["value": v], path: "value")
        } else if o["state"] == nil, o["badge"] == nil {
            throw Problem(description: "The output has no \"view\"")
        }
        if let s = o["state"] { out.state = JSONValue(any: s) }
        switch o["badge"] {
        case let s as String: out.badge = s.isEmpty ? nil : s
        case let n as NSNumber: out.badge = n.stringValue
        default: break
        }
        return out
    }
}

/// One block of a view.
struct CWNode {
    let type: String
    /// The block's own key's value: `{"text": "Hi"}` → "Hi".
    let main: Any?
    /// Every field, with an object main value's fields merged in.
    let p: [String: Any]
    var children: [CWNode] = []
    /// Where it is in the output, for errors and identity.
    let path: String

    /// In priority order: `{"button": "Go", "symbol": "play"}` is a button.
    static let types = ["vstack", "hstack", "zstack", "grid", "scroll", "rows", "button", "toggle", "field", "menu",
                        "value", "ring", "meter", "progress", "chart", "chip", "image", "shape", "symbol", "text",
                        "spacer", "divider"]

    static func parse(_ raw: Any, path: String) throws -> CWNode {
        if let s = raw as? String { return CWNode(type: "text", main: s, p: ["text": s], path: path) }
        guard let o = raw as? [String: Any] else {
            throw CustomWidgetOutput.Problem(description: "\(path): a block must be an object, such as {\"text\": \"Hi\"}")
        }
        guard let type = types.first(where: { o[$0] != nil }) else {
            let keys = o.keys.sorted().prefix(4).joined(separator: ", ")
            throw CustomWidgetOutput.Problem(description: "\(path): unknown block (fields: \(keys)). Blocks: \(types.joined(separator: ", "))")
        }
        let main = o[type]
        var p = o
        if let m = main as? [String: Any], !["scroll"].contains(type) {
            for (k, v) in m where p[k] == nil || k == "value" || k == "text" { p[k] = v }
        }
        var node = CWNode(type: type, main: main, p: p, path: path)
        switch type {
        case "vstack", "hstack", "zstack", "grid":
            guard let list = main as? [Any] else {
                throw CustomWidgetOutput.Problem(description: "\(path).\(type) must be a list of blocks")
            }
            node.children = try list.enumerated().map { try parse($1, path: "\(path).\(type)[\($0)]") }
        case "scroll":
            if let list = main as? [Any] {
                node.children = try list.enumerated().map { try parse($1, path: "\(path).scroll[\($0)]") }
            } else if let m = main {
                node.children = [try parse(m, path: "\(path).scroll")]
            }
        case "rows":
            guard main is [Any] else { throw CustomWidgetOutput.Problem(description: "\(path).rows must be a list of rows") }
        default: break
        }
        return node
    }

    func string(_ key: String) -> String? {
        switch p[key] {
        case let s as String: s
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): n.stringValue
        default: nil
        }
    }

    func number(_ key: String) -> Double? { (p[key] as? NSNumber)?.doubleValue }
    func bool(_ key: String) -> Bool? { (p[key] as? NSNumber).map(\.boolValue) }

    var mainText: String? {
        switch main {
        case let s as String: s
        case let n as NSNumber: n.stringValue
        default: nil
        }
    }

    var mainNumber: Double? { (main as? NSNumber)?.doubleValue ?? number("value") }

    /// The action this block runs: its `action`, or `{"id": …}` for a bare `id`.
    var action: [String: Any]? {
        if let a = p["action"] as? [String: Any] { return a }
        if let id = p["id"] as? String { return ["id": id] }
        return nil
    }
}

// MARK: - Colours

enum CWColor {
    static func named(_ name: String) -> Color? {
        switch name.lowercased() {
        case "primary": .primary
        case "secondary": .secondary
        case "tertiary": Color.primary.opacity(0.3)
        case "accent": .accentColor
        case "red": Color(nsColor: .systemRed)
        case "orange": Color(nsColor: .systemOrange)
        case "yellow": Color(nsColor: .systemYellow)
        case "green": Color(nsColor: .systemGreen)
        case "teal": Color(nsColor: .systemTeal)
        case "blue": Color(nsColor: .systemBlue)
        case "purple": Color(nsColor: .systemPurple)
        case "pink": Color(nsColor: .systemPink)
        case "gray", "grey": Color(nsColor: .systemGray)
        case "clear": .clear
        default: hex(name).map { Color(nsColor: $0) }
        }
    }

    static func hex(_ s: String) -> NSColor? {
        var h = s.trimmingCharacters(in: .whitespaces)
        guard h.hasPrefix("#") else { return nil }
        h.removeFirst()
        if h.count == 3 { h = h.map { "\($0)\($0)" }.joined() }
        guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
        let has = h.count == 8
        let r = Double((v >> (has ? 24 : 16)) & 0xFF) / 255, g = Double((v >> (has ? 16 : 8)) & 0xFF) / 255
        let b = Double((v >> (has ? 8 : 0)) & 0xFF) / 255, a = has ? Double(v & 0xFF) / 255 : 1
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// A name, a hex string, or `{"light": …, "dark": …}`.
    static func parse(_ raw: Any?) -> Color? {
        if let s = raw as? String { return named(s) }
        if let o = raw as? [String: Any], let l = o["light"] as? String, let d = o["dark"] as? String {
            let light = hex(l) ?? NSColor(named(l) ?? .primary), dark = hex(d) ?? NSColor(named(d) ?? .primary)
            return Color(nsColor: NSColor(name: nil) { a in a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light })
        }
        return nil
    }

    /// A fill: a colour, `{"gradient": [colours]}`, or nil.
    static func fill(_ raw: Any?) -> AnyShapeStyle? {
        if let o = raw as? [String: Any], let list = o["gradient"] as? [Any] {
            let colors = list.compactMap(parse)
            guard colors.count >= 2 else { return colors.first.map(AnyShapeStyle.init) }
            let angle = (o["angle"] as? NSNumber)?.doubleValue ?? 135
            let r = angle * .pi / 180
            let start = UnitPoint(x: 0.5 - cos(r) / 2, y: 0.5 - sin(r) / 2)
            let end = UnitPoint(x: 0.5 + cos(r) / 2, y: 0.5 + sin(r) / 2)
            return AnyShapeStyle(LinearGradient(colors: colors, startPoint: start, endPoint: end))
        }
        return parse(raw).map(AnyShapeStyle.init)
    }
}

// MARK: - Drawing a view

/// What a widget's view asks for: an action, with a control's value.
typealias CWPerform = ([String: Any], Any?) -> Void

/// A script's view, under the widget's header, on the widget's 14pt edges.
struct CustomWidgetBody: View {
    let node: CWNode
    let folder: URL?
    let data: URL?
    let version: UUID
    var perform: CWPerform = { _, _ in }

    var body: some View {
        CWBlock(node: node, env: CWEnv(folder: folder, data: data, perform: perform))
            .padding(.horizontal, Theme.Widget.edge)
            .padding(.bottom, Theme.Widget.edge)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .animation(.smooth(duration: 0.3), value: version)
    }
}

struct CWEnv {
    let folder: URL?
    let data: URL?
    let perform: CWPerform

    func file(_ path: String) -> URL? {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        for base in [folder, data].compactMap({ $0 }) {
            let url = base.appendingPathComponent(expanded)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return folder?.appendingPathComponent(expanded)
    }
}

struct CWBlock: View {
    let node: CWNode
    let env: CWEnv

    var body: some View {
        styled(content)
    }

    private var spacing: CGFloat? { node.number("spacing").map { CGFloat($0) } }

    private var hAlign: HorizontalAlignment {
        switch node.string("align") {
        case "center": .center
        case "trailing": .trailing
        default: .leading
        }
    }

    private var vAlign: VerticalAlignment {
        switch node.string("align") {
        case "top": .top
        case "bottom": .bottom
        case "baseline", "firstTextBaseline": .firstTextBaseline
        default: .center
        }
    }

    @ViewBuilder private var content: some View {
        switch node.type {
        case "vstack":
            VStack(alignment: hAlign, spacing: spacing ?? Theme.Space.xs) { children }
                .frame(maxWidth: .infinity, alignment: Alignment(horizontal: hAlign, vertical: .center))
        case "hstack":
            HStack(alignment: vAlign, spacing: spacing ?? Theme.Space.s) { children }
        case "zstack":
            ZStack { children }
        case "grid":
            let columns = max(1, Int(node.number("columns") ?? 2))
            let gap = spacing ?? Theme.Space.xs
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: gap), count: columns), spacing: gap) { children }
        case "scroll":
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: spacing ?? Theme.Space.xs) { children }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
        case "spacer":
            Spacer(minLength: node.number("min").map { CGFloat($0) } ?? 0)
        case "divider":
            Rectangle().fill(Theme.Stroke.barDivider).frame(height: 1)
        case "text":
            CWText(node: node)
        case "value":
            CWValue(node: node)
        case "symbol":
            CWSymbol(name: node.mainText ?? node.string("name") ?? "questionmark", node: node)
        case "shape":
            CWShape(node: node)
        case "image":
            CWImage(node: node, env: env)
        case "ring":
            CWRing(node: node)
        case "meter":
            CWMeter(node: node)
        case "progress":
            if let v = node.mainNumber {
                // The meters' bar, so the two match.
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.Fill.selected)
                        Capsule().fill(CWColor.parse(node.p["color"]) ?? .accentColor)
                            .frame(width: max(v > 0 ? 3 : 0, geo.size.width * min(1, max(0, v))))
                    }
                }
                .frame(height: 3)
            } else {
                ProgressView().controlSize(.small)
            }
        case "chart":
            CWChart(node: node)
        case "rows":
            CWRows(node: node, env: env)
        case "chip":
            CWChip(node: node)
        case "button":
            CWButton(node: node, env: env)
        case "toggle":
            CWToggle(node: node, env: env)
        case "field":
            CWField(node: node, env: env)
        case "menu":
            CWMenu(node: node, env: env)
        default:
            EmptyView()
        }
    }

    private var children: some View {
        ForEach(Array(node.children.enumerated()), id: \.offset) { i, child in
            CWBlock(node: child, env: env).id(child.string("key") ?? "\(i)")
        }
    }

    /// What every block takes: size, padding, colour, background, corner,
    /// opacity, effect, tooltip, and a click.
    @ViewBuilder private func styled<V: View>(_ v: V) -> some View {
        let corner = node.number("corner").map { CGFloat($0) } ?? 0
        let clickable = node.action != nil && !["button", "toggle", "field", "menu", "rows"].contains(node.type)
        v
            .modifier(CWForeground(color: node.type == "shape" ? nil : CWColor.parse(node.p["color"])))
            .padding(padding)
            .modifier(CWFrame(width: node.p["width"], height: node.p["height"]))
            .background {
                if let fill = CWColor.fill(node.p["background"]) {
                    RoundedRectangle(cornerRadius: corner, style: .continuous).fill(fill)
                } else if let img = (node.p["background"] as? [String: Any])?["image"] as? String,
                          let url = env.file(img), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFill()
                        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .opacity(node.number("opacity") ?? 1)
            .modifier(CWEffect(effect: node.type == "symbol" ? nil : node.string("effect")))
            .modifier(CWHelp(text: node.string("help")))
            .modifier(CWClick(action: clickable ? node.action : nil, perform: env.perform))
    }

    private var padding: EdgeInsets {
        if let n = node.number("padding") { let v = CGFloat(n); return EdgeInsets(top: v, leading: v, bottom: v, trailing: v) }
        if let a = node.p["padding"] as? [NSNumber], a.count == 2 {
            let v = CGFloat(a[0].doubleValue), h = CGFloat(a[1].doubleValue)
            return EdgeInsets(top: v, leading: h, bottom: v, trailing: h)
        }
        if let a = node.p["padding"] as? [NSNumber], a.count == 4 {
            return EdgeInsets(top: CGFloat(a[0].doubleValue), leading: CGFloat(a[3].doubleValue),
                              bottom: CGFloat(a[2].doubleValue), trailing: CGFloat(a[1].doubleValue))
        }
        return EdgeInsets()
    }
}

private struct CWForeground: ViewModifier {
    let color: Color?
    func body(content: Content) -> some View {
        if let color { content.foregroundStyle(color) } else { content }
    }
}

/// `width`/`height`: points, or "fill".
private struct CWFrame: ViewModifier {
    let width: Any?
    let height: Any?
    func body(content: Content) -> some View {
        let w = (width as? NSNumber).map { CGFloat($0.doubleValue) }
        let h = (height as? NSNumber).map { CGFloat($0.doubleValue) }
        content
            .frame(width: w, height: h)
            .frame(maxWidth: width as? String == "fill" ? .infinity : nil,
                   maxHeight: height as? String == "fill" ? .infinity : nil)
    }
}

private struct CWHelp: ViewModifier {
    let text: String?
    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

private struct CWClick: ViewModifier {
    let action: [String: Any]?
    let perform: CWPerform
    @State private var hovering = false

    func body(content: Content) -> some View {
        if let action {
            content
                .contentShape(Rectangle())
                .brightness(hovering ? 0.04 : 0)
                .onHover { hovering = $0 }
                .onTapGesture { perform(action, nil) }
                .accessibilityAddTraits(.isButton)
        } else {
            content
        }
    }
}

/// `effect` on a block that isn't a symbol (symbols use Apple's effects).
private struct CWEffect: ViewModifier {
    let effect: String?
    @State private var on = false

    func body(content: Content) -> some View {
        switch effect {
        case "pulse", "breathe":
            content.opacity(on ? 0.45 : 1).scaleEffect(effect == "breathe" && on ? 1.04 : 1)
                .animation(.easeInOut(duration: effect == "pulse" ? 0.8 : 1.6).repeatForever(autoreverses: true), value: on)
                .onAppear { on = true }
        case "rotate":
            content.rotationEffect(.degrees(on ? 360 : 0))
                .animation(.linear(duration: 2).repeatForever(autoreverses: false), value: on)
                .onAppear { on = true }
        case "bounce":
            content.offset(y: on ? -3 : 0)
                .animation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true), value: on)
                .onAppear { on = true }
        case "wiggle":
            content.rotationEffect(.degrees(on ? 4 : -4))
                .animation(.easeInOut(duration: 0.15).repeatForever(autoreverses: true), value: on)
                .onAppear { on = true }
        default:
            content
        }
    }
}

// MARK: - Pieces

private struct CWText: View {
    let node: CWNode

    var body: some View {
        let raw = node.mainText ?? node.string("text") ?? ""
        let style = node.string("style") ?? "body"
        let text: Text = node.bool("markdown") == true
            ? Text((try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(raw))
            : Text(raw)
        text
            .font(Self.font(style))
            .modifier(CWSecondary(on: style == "caption" && node.p["color"] == nil))
            .lineLimit(node.number("lines").map { Int($0) })
            .multilineTextAlignment(node.string("align") == "center" ? .center : node.string("align") == "trailing" ? .trailing : .leading)
            .truncationMode(.tail)
            .contentTransition(node.string("key") != nil ? .numericText() : .identity)
    }

    static func font(_ style: String) -> Font {
        switch style {
        case "title": .toasty(Theme.Size.title, .semibold)
        case "value": .toasty(Theme.Size.display, .semibold).monospacedDigit()
        case "headline": .toasty(Theme.Size.control, .medium)
        case "caption": .toasty(Theme.Size.meta)
        case "mono": .toasty(Theme.Size.meta, design: .monospaced)
        default: .toasty(Theme.Size.control)
        }
    }
}

private struct CWSecondary: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.foregroundStyle(.secondary) } else { content }
    }
}

/// The big-number glance of every Small widget.
private struct CWValue: View {
    let node: CWNode

    var body: some View {
        let text = node.string("text") ?? node.mainText ?? "—"
        VStack(alignment: .leading, spacing: 2) {
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(text)
                    .font(.toasty(Theme.Size.display, .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .contentTransition(.numericText())
                if let unit = node.string("unit") {
                    Text(unit).font(.toasty(Theme.Size.control, .medium)).foregroundStyle(.secondary)
                }
            }
            if let caption = node.string("caption") {
                Text(caption).font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary).lineLimit(1)
            }
            if let footer = node.string("footer") {
                Text(footer).font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary).lineLimit(1)
                    .padding(.top, Theme.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

private struct CWSymbol: View {
    let name: String
    let node: CWNode

    var body: some View {
        let size = node.number("size").map { CGFloat($0) } ?? Theme.Size.control
        let image = Image(systemName: name).font(.system(size: size, weight: Self.weight(node.string("weight"))))
        switch node.string("effect") {
        case "pulse": image.symbolEffect(.pulse, options: .repeating)
        case "bounce": image.symbolEffect(.bounce, options: .repeating)
        case "breathe": image.symbolEffect(.breathe, options: .repeating)
        case "wiggle": image.symbolEffect(.wiggle, options: .repeating)
        case "rotate": image.symbolEffect(.rotate, options: .repeating)
        default: image
        }
    }

    static func weight(_ s: String?) -> Font.Weight {
        switch s {
        case "light": .light
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        default: .regular
        }
    }
}

private struct CWShape: View {
    let node: CWNode

    var body: some View {
        let fill = CWColor.fill(node.p["color"]) ?? CWColor.fill(node.p["fill"]) ?? AnyShapeStyle(Theme.Fill.selected)
        switch node.mainText ?? "rect" {
        case "circle": Circle().fill(fill)
        case "capsule": Capsule().fill(fill)
        default: RoundedRectangle(cornerRadius: node.number("corner").map { CGFloat($0) } ?? 0, style: .continuous).fill(fill)
        }
    }
}

private struct CWRing: View {
    let node: CWNode

    var body: some View {
        let value = min(1, max(0, node.mainNumber ?? 0))
        let size = node.number("size").map { CGFloat($0) } ?? 52
        let line = node.number("lineWidth").map { CGFloat($0) } ?? 6
        let color = CWColor.parse(node.p["color"]) ?? (value >= 0.9 ? StatusColor.needsInput : .accentColor)
        ZStack {
            Circle().stroke(Theme.Fill.selected, lineWidth: line)
            Circle().trim(from: 0, to: value)
                .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(-90))
            if let center = node.p["center"] as? [String: Any], let symbol = center["symbol"] as? String {
                Image(systemName: symbol).font(.toasty(Theme.Size.control, .semibold))
            } else {
                Text(node.string("center") ?? "\(Int((value * 100).rounded()))%")
                    .font(.toasty(Theme.Size.control, .semibold)).monospacedDigit()
                    .contentTransition(.numericText())
            }
        }
        .frame(width: size - line, height: size - line)
        .frame(width: size, height: size)
    }
}

private struct CWMeter: View {
    let node: CWNode

    var body: some View {
        let value = min(1, max(0, node.mainNumber ?? 0))
        let color = CWColor.parse(node.p["color"]) ?? (value >= 0.9 ? StatusColor.needsInput : .accentColor)
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Text(node.string("label") ?? "").font(.toasty(Theme.Size.control)).lineLimit(1)
                Spacer(minLength: Theme.Space.xs)
                if let detail = node.string("detail") {
                    Text(detail).font(.toasty(Theme.Size.meta)).foregroundStyle(.tertiary).lineLimit(1)
                }
                Text(node.string("percent") ?? "\(Int((value * 100).rounded()))%")
                    .font(.toasty(Theme.Size.meta, design: .monospaced)).foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.Fill.selected)
                    Capsule().fill(color).frame(width: max(value > 0 ? 3 : 0, geo.size.width * value))
                }
            }
            .frame(height: 3)
        }
        .frame(minHeight: 32)
    }
}

private struct CWChip: View {
    let node: CWNode

    var body: some View {
        let text = node.mainText ?? node.string("text") ?? ""
        let color = CWColor.parse(node.p["color"])
        HStack(spacing: 3) {
            if let s = node.string("symbol") { Image(systemName: s).font(.toasty(Theme.Glyph.small, .semibold)) }
            Text(text).font(.toasty(Theme.Size.caption, .medium)).lineLimit(1)
        }
        .foregroundStyle(color ?? .secondary)
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(Capsule().fill(color.map { $0.opacity(0.15) } ?? Theme.Fill.subtle))
    }
}

private struct CWImage: View {
    let node: CWNode
    let env: CWEnv

    var body: some View {
        let source = node.mainText ?? node.string("path") ?? node.string("url")
        let fill = node.string("fit") == "fill" || node.bool("fill") == true
        Group {
            if let b64 = node.string("data"), let data = Data(base64Encoded: b64), let image = NSImage(data: data) {
                CWNSImage(image: image, fill: fill)
            } else if let source, let url = URL(string: source), ["http", "https"].contains(url.scheme ?? "") {
                CWRemoteImage(url: url, fill: fill)
            } else if let source, let url = env.file(source), let image = NSImage(contentsOf: url) {
                CWNSImage(image: image, fill: fill)
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: node.number("corner").map { CGFloat($0) } ?? 0, style: .continuous))
    }
}

/// An image that animates (GIFs) and scales to fit or fill.
private struct CWNSImage: NSViewRepresentable {
    let image: NSImage
    let fill: Bool

    func makeNSView(context: Context) -> NSImageView {
        let v = NSImageView()
        v.animates = true
        v.imageFrameStyle = .none
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        v.setContentHuggingPriority(.defaultLow, for: .horizontal)
        v.setContentHuggingPriority(.defaultLow, for: .vertical)
        return v
    }

    func updateNSView(_ v: NSImageView, context: Context) {
        v.image = image
        v.imageScaling = fill ? .scaleAxesIndependently : .scaleProportionallyUpOrDown
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else { return .zero }
        let w = proposal.width ?? natural.width, h = proposal.height ?? natural.height
        if fill { return CGSize(width: w, height: h) }
        let scale = min(w / natural.width, h / natural.height)
        return CGSize(width: natural.width * scale, height: natural.height * scale)
    }
}

/// An image from the web, kept in memory once loaded.
private struct CWRemoteImage: View {
    let url: URL
    let fill: Bool
    @State private var image: NSImage?
    @MainActor private static var cache: [URL: NSImage] = [:]

    var body: some View {
        Group {
            if let image = image ?? Self.cache[url] {
                CWNSImage(image: image, fill: fill)
            } else {
                Color.clear
            }
        }
        .task(id: url) {
            if Self.cache[url] != nil { return }
            guard let (data, _) = try? await URLSession.shared.data(from: url), let img = NSImage(data: data) else { return }
            Self.cache[url] = img
            image = img
        }
    }
}

private struct CWChart: View {
    let node: CWNode

    struct Point: Identifiable {
        let id: Int
        let series: String
        let x: Double
        let label: String?
        let y: Double
    }

    private func points(_ raw: Any?, series: String) -> [Point] {
        guard let list = raw as? [Any] else { return [] }
        return list.enumerated().compactMap { i, p in
            if let n = p as? NSNumber { return Point(id: i, series: series, x: Double(i), label: nil, y: n.doubleValue) }
            guard let o = p as? [String: Any], let y = (o["y"] as? NSNumber)?.doubleValue else { return nil }
            if let x = o["x"] as? NSNumber { return Point(id: i, series: series, x: x.doubleValue, label: nil, y: y) }
            return Point(id: i, series: series, x: Double(i), label: o["x"] as? String, y: y)
        }
    }

    var body: some View {
        let kind = node.mainText ?? node.string("kind") ?? "line"
        let series: [(name: String, color: Color, points: [Point])] = {
            if let list = node.p["series"] as? [[String: Any]] {
                return list.enumerated().map { i, s in
                    let name = s["name"] as? String ?? "Series \(i + 1)"
                    return (name, CWColor.parse(s["color"]) ?? Self.palette[i % Self.palette.count], points(s["points"], series: name))
                }
            }
            return [("", CWColor.parse(node.p["color"]) ?? .accentColor, points(node.p["points"], series: ""))]
        }()
        let all = series.flatMap(\.points)
        let lo = node.number("min") ?? min(0, all.map(\.y).min() ?? 0)
        let hi = node.number("max") ?? max(lo + 1, all.map(\.y).max() ?? 1)
        let labelled = all.contains { $0.label != nil }
        Chart {
            ForEach(series, id: \.name) { s in
                ForEach(s.points) { p in
                    switch kind {
                    case "bar":
                        // Bars stand in categories (one per point), so each gets a width.
                        BarMark(x: .value("x", p.label ?? (labelled ? "\(p.id)" : String(format: "%08.2f", p.x))),
                                y: .value("y", p.y))
                            .foregroundStyle(s.color).cornerRadius(2)
                            .position(by: .value("series", s.name))
                    case "area":
                        AreaMark(x: .value("x", p.x), y: .value("y", p.y), series: .value("series", s.name))
                            .foregroundStyle(LinearGradient(colors: [s.color.opacity(0.45), s.color.opacity(0.05)],
                                                            startPoint: .top, endPoint: .bottom))
                            .interpolationMethod(.monotone)
                        LineMark(x: .value("x", p.x), y: .value("y", p.y), series: .value("series", s.name))
                            .foregroundStyle(s.color).interpolationMethod(.monotone)
                    case "point":
                        PointMark(x: .value("x", p.x), y: .value("y", p.y)).foregroundStyle(s.color).symbolSize(16)
                    default:
                        LineMark(x: .value("x", p.x), y: .value("y", p.y), series: .value("series", s.name))
                            .foregroundStyle(s.color).interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    }
                }
            }
        }
        .chartYScale(domain: lo...hi)
        .chartXAxis(node.bool("axes") == true ? .automatic : .hidden)
        .chartYAxis(node.bool("axes") == true ? .automatic : .hidden)
        .chartLegend(series.count > 1 && node.bool("legend") != false ? .visible : .hidden)
        .frame(minHeight: 24)
    }

    static let palette: [Color] = [.accentColor, Color(nsColor: .systemOrange), Color(nsColor: .systemGreen),
                                   Color(nsColor: .systemPurple), Color(nsColor: .systemPink)]
}

/// The built-in widgets' rows: a glyph, a title and its quieter subtitle,
/// a trailing value; a click runs the row's action.
private struct CWRows: View {
    let node: CWNode
    let env: CWEnv

    var body: some View {
        let rows = (node.main as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                let action = (r["action"] as? [String: Any]) ?? (r["id"] as? String).map { ["id": $0] }
                let color = CWColor.parse(r["color"])
                WidgetRow(label: r["title"] as? String ?? "", detail: r["subtitle"] as? String,
                          mono: r["mono"] as? Bool ?? false, quiet: r["quiet"] as? Bool ?? false,
                          truncation: .tail, action: action.map { a in { env.perform(a, nil) } }) {
                    if let s = r["symbol"] as? String {
                        Image(systemName: s).font(.toasty(Theme.Size.meta)).foregroundStyle(color ?? .secondary)
                            .modifier(CWSymbolEffect(effect: r["effect"] as? String))
                    } else {
                        EmptyView()
                    }
                } trailing: {
                    if let t = r["trailing"] {
                        RowValue(text: (t as? String) ?? (t as? NSNumber)?.stringValue ?? "")
                    }
                }
                .modifier(CWHelp(text: r["help"] as? String))
                .id(r["key"] as? String ?? "\(i)")
            }
        }
        // The rows' own inset is the widget's edge.
        .padding(.horizontal, -Theme.Widget.edge)
    }
}

private struct CWSymbolEffect: ViewModifier {
    let effect: String?
    func body(content: Content) -> some View {
        switch effect {
        case "pulse": content.symbolEffect(.pulse, options: .repeating)
        case "bounce": content.symbolEffect(.bounce, options: .repeating)
        case "rotate": content.symbolEffect(.rotate, options: .repeating)
        default: content
        }
    }
}

// MARK: - Controls

private struct CWButton: View {
    let node: CWNode
    let env: CWEnv

    var body: some View {
        let title = node.mainText ?? node.string("title")
        let symbol = node.string("symbol")
        let run = { if let a = node.action { env.perform(a, nil) } }
        if let title, !title.isEmpty {
            Button(action: run) {
                HStack(spacing: Theme.Space.xs) {
                    if let symbol { Image(systemName: symbol) }
                    Text(title)
                }
            }
            .buttonStyle(WidgetButtonStyle(prominent: node.bool("prominent") ?? false))
        } else {
            InspectorControl(symbol: symbol ?? "circle", tooltip: Tooltip(title: node.string("help") ?? "")) { run() }
        }
    }
}

private struct CWToggle: View {
    let node: CWNode
    let env: CWEnv
    @State private var on: Bool?

    var body: some View {
        let initial = node.bool("on") ?? node.bool("value") ?? false
        HStack(spacing: Theme.Space.m) {
            Text(node.mainText ?? "").font(.toasty(Theme.Size.control))
            Spacer(minLength: Theme.Space.s)
            Toggle(node.mainText ?? "", isOn: Binding(get: { on ?? initial }, set: { v in
                on = v
                if let a = node.action { env.perform(a, v) }
            }))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
        }
        .onChange(of: initial) { _, _ in on = nil }
    }
}

private struct CWField: View {
    let node: CWNode
    let env: CWEnv
    @State private var text = ""

    var body: some View {
        TextField(node.string("placeholder") ?? node.mainText ?? "", text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.toasty(Theme.Size.control))
            .onSubmit {
                if let a = node.action { env.perform(a, text) }
                if node.bool("keep") != true { text = "" }
            }
    }
}

private struct CWMenu: View {
    let node: CWNode
    let env: CWEnv
    @State private var picked: String?

    var body: some View {
        let items = (node.p["items"] as? [Any] ?? []).compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
        let selected = picked ?? node.string("selected") ?? items.first ?? ""
        Picker(node.mainText ?? "", selection: Binding(get: { selected }, set: { v in
            picked = v
            if let a = node.action { env.perform(a, v) }
        })) {
            ForEach(items, id: \.self) { Text($0).tag($0) }
        }
        .pickerStyle(.menu)
        .labelsHidden(node.mainText?.isEmpty ?? true)
        .fixedSize()
    }
}

private extension View {
    @ViewBuilder func labelsHidden(_ hidden: Bool) -> some View {
        if hidden { labelsHidden() } else { self }
    }
}

// MARK: - The whole widget

/// A custom widget's inside: the header (its name and symbol, its badge),
/// then the script's view, or what's wrong.
struct CustomWidgetTile: View {
    let definition: CustomWidgetDefinition?
    let widgetID: String
    let output: CustomWidgetOutput?
    let problem: String?
    var halted = false
    var retry: () -> Void = {}
    var perform: CWPerform = { _, _ in }
    /// Fit: reports the height its content wants.
    var fitReport: ((CGFloat) -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            WidgetHeader(kind: .custom, title: definition?.name ?? widgetID, symbol: definition?.symbol,
                         icon: definition?.iconImage) {
                if let badge = output?.badge { InspectorChip(text: badge) }
            }
            ZStack(alignment: .bottom) {
                if let node = output?.view {
                    let body = CustomWidgetBody(node: node, folder: definition?.folder,
                                                data: CustomWidgets.dataFolder(for: widgetID),
                                                version: output?.version ?? UUID(), perform: perform)
                    if let fitReport {
                        body.fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fitReport($0) }
                            .frame(maxHeight: .infinity, alignment: .top)
                    } else {
                        body
                    }
                } else if problem == nil {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let problem {
                    CWProblem(text: problem, alone: output?.view == nil, halted: halted, retry: retry)
                }
            }
        }
    }
}

/// What's wrong: centred when there's nothing else to show, else a bar at
/// the bottom over the last view.
private struct CWProblem: View {
    let text: String
    let alone: Bool
    let halted: Bool
    let retry: () -> Void

    var body: some View {
        if alone {
            VStack(spacing: Theme.Space.s) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(StatusColor.needsInput)
                Text(text).font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(5).textSelection(.enabled)
                if halted { Button("Retry", action: retry).buttonStyle(WidgetButtonStyle()) }
            }
            .padding(.horizontal, Theme.Widget.edge)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: Theme.Space.xs) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusColor.needsInput)
                Text(text).lineLimit(2)
                Spacer(minLength: 0)
                if halted { Button("Retry", action: retry).buttonStyle(.link) }
            }
            .font(.toasty(Theme.Size.caption))
            .padding(.horizontal, Theme.Space.s)
            .padding(.vertical, Theme.Space.xs + 1)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous).fill(Theme.Surface.floating))
            .help(text)
            .padding(Theme.Space.s)
        }
    }
}
