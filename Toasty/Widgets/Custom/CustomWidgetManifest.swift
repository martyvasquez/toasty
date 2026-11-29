import AppKit
import Combine
import CoreServices
import Foundation

// MARK: - Custom widgets (an experiment)
//
// Widgets you make yourself: a folder in Toasty's Widgets folder holding a
// `widget.json` and a script in any language. Toasty runs the script when
// something happens (`CustomWidgetRunner`), passing what happened as JSON
// on stdin; the script prints JSON saying what to draw, and Toasty draws it
// with the built-in widgets' parts (`CustomWidgetView`). The guide written
// for the people who make them is "Making Your Own Toasty Widgets".
//
// The rest of the app knows them as `WidgetKind.custom` and
// `WidgetItem.custom` (the folder's name).

/// Any JSON value, kept as it came (widget options and state).
nonisolated enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([JSONValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): try c.encode(n)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    /// From a JSONSerialization value.
    init(any: Any?) {
        switch any {
        case nil, is NSNull: self = .null
        case let n as NSNumber:
            // (JSONSerialization's booleans are NSNumbers too.)
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) } else { self = .number(n.doubleValue) }
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map { JSONValue(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { JSONValue(any: $0) })
        default: self = .null
        }
    }

    /// As a JSONSerialization value.
    var any: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        case .number(let n): n == n.rounded() && abs(n) < 1e15 ? Int(n) as Any : n as Any
        case .string(let s): s
        case .array(let a): a.map(\.any)
        case .object(let o): o.mapValues(\.any)
        }
    }

    var string: String? { if case .string(let s) = self { s } else { nil } }
    var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
}

// MARK: - The manifest

nonisolated struct CustomWidgetManifest: Equatable {
    enum Mode: String { case once, live }

    struct Option: Equatable, Identifiable {
        enum Kind: String { case text, number, toggle, choice, secret }
        let id: String
        let kind: Kind
        let label: String
        var placeholder: String?
        var choices: [String] = []
        var defaultValue: JSONValue = .null
    }

    var name: String
    var run: String
    var symbol: String?
    var icon: String?
    var description: String?
    var sizes: [WidgetPreset]
    var mode: Mode
    var every: TimeInterval?
    var on: [String]
    var watch: [String]
    /// Asks before it may use the network; `internetReason` says why.
    var internet: Bool
    var internetReason: String?
    var options: [Option]
    var fit: Bool

    /// The manifest's problems, in words for the widget's tile and `check`.
    struct Problem: Error, CustomStringConvertible {
        let description: String
    }

    static func parse(_ data: Data) throws -> CustomWidgetManifest {
        let root: Any
        do { root = try JSONSerialization.jsonObject(with: data) } catch {
            throw Problem(description: "widget.json isn't valid JSON: \(Self.jsonError(error))")
        }
        guard let o = root as? [String: Any] else { throw Problem(description: "widget.json must be a JSON object") }
        let known: Set<String> = ["name", "run", "symbol", "icon", "description", "sizes", "mode", "every",
                                  "on", "watch", "internet", "options", "fit"]
        if let extra = o.keys.filter({ !known.contains($0) }).sorted().first {
            throw Problem(description: "widget.json: unknown field \"\(extra)\"")
        }
        guard let name = o["name"] as? String, !name.isEmpty else { throw Problem(description: "widget.json needs a \"name\"") }
        guard let run = o["run"] as? String, !run.isEmpty else { throw Problem(description: "widget.json needs \"run\": the command to run") }

        var sizes = WidgetPreset.allCases
        if let raw = o["sizes"] {
            guard let list = raw as? [String], !list.isEmpty else { throw Problem(description: "\"sizes\" must be a list such as [\"small\", \"medium\"]") }
            sizes = try list.map { s in
                guard let p = WidgetPreset(rawValue: s) else { throw Problem(description: "\"sizes\": unknown size \"\(s)\" (small, slim, medium or large)") }
                return p
            }
            sizes = WidgetPreset.allCases.filter(sizes.contains)
        }

        var mode = Mode.once
        if let raw = o["mode"] {
            guard let s = raw as? String, let m = Mode(rawValue: s) else { throw Problem(description: "\"mode\" is \"once\" or \"live\"") }
            mode = m
        }

        var every: TimeInterval?
        if let raw = o["every"] {
            guard let t = duration(raw), t >= 1 else { throw Problem(description: "\"every\" is a time such as \"5s\", \"1m\" or \"1h\" (at least 1s)") }
            every = t
        }

        func strings(_ key: String) throws -> [String] {
            guard let raw = o[key] else { return [] }
            guard let list = raw as? [String] else { throw Problem(description: "\"\(key)\" must be a list of strings") }
            return list
        }
        let on = try strings("on")
        for e in on where !e.hasSuffix("*") && !CustomWidgetEvents.types.contains(e) {
            throw Problem(description: "\"on\": unknown event \"\(e)\"")
        }

        var internet = false
        var reason: String?
        switch o["internet"] {
        case nil: break
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID(): internet = n.boolValue
        case let s as String: internet = true; reason = s.isEmpty ? nil : s
        default: throw Problem(description: "\"internet\" is true, or a short reason in words")
        }

        var options: [Option] = []
        if let raw = o["options"] {
            guard let list = raw as? [[String: Any]] else { throw Problem(description: "\"options\" must be a list of objects") }
            for (i, opt) in list.enumerated() {
                guard let id = opt["id"] as? String, !id.isEmpty else { throw Problem(description: "option \(i + 1) needs an \"id\"") }
                guard let t = opt["type"] as? String, let kind = Option.Kind(rawValue: t) else {
                    throw Problem(description: "option \"\(id)\": \"type\" is text, number, toggle, choice or secret")
                }
                var option = Option(id: id, kind: kind, label: opt["label"] as? String ?? id)
                option.placeholder = opt["placeholder"] as? String
                option.choices = opt["choices"] as? [String] ?? []
                if kind == .choice, option.choices.isEmpty { throw Problem(description: "option \"\(id)\": a choice needs \"choices\"") }
                option.defaultValue = JSONValue(any: opt["default"])
                if option.defaultValue == .null {
                    switch kind {
                    case .toggle: option.defaultValue = .bool(false)
                    case .choice: option.defaultValue = .string(option.choices[0])
                    default: break
                    }
                }
                options.append(option)
            }
        }

        return CustomWidgetManifest(
            name: name, run: run, symbol: o["symbol"] as? String, icon: o["icon"] as? String,
            description: o["description"] as? String, sizes: sizes, mode: mode, every: every,
            on: on, watch: try strings("watch"), internet: internet, internetReason: reason,
            options: options, fit: o["fit"] as? Bool ?? false)
    }

    /// "5s", "2m", "1h", or a number of seconds.
    static func duration(_ raw: Any) -> TimeInterval? {
        if let n = raw as? Double { return n }
        guard let s = (raw as? String)?.trimmingCharacters(in: .whitespaces).lowercased(), let unit = s.last else { return nil }
        let scale: Double? = switch unit { case "s": 1; case "m": 60; case "h": 3600; default: nil }
        guard let scale else { return Double(s) }
        return Double(s.dropLast()).map { $0 * scale }
    }

    /// Whether a `once` widget is started for this event type.
    func listens(to type: String) -> Bool {
        if mode == .live || CustomWidgetEvents.alwaysSent.contains(type) { return true }
        return on.contains { $0 == type || ($0.hasSuffix("*") && type.hasPrefix(String($0.dropLast()))) }
    }

    static func jsonError(_ error: Error) -> String {
        let text = (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription
        return text.replacingOccurrences(of: "The data couldn’t be read because it isn’t in the correct format.", with: "bad JSON")
    }
}

// MARK: - One widget folder

/// A folder in the Widgets folder: its manifest, or what's wrong with it.
nonisolated struct CustomWidgetDefinition: Identifiable, Equatable {
    /// The folder's name.
    let id: String
    let folder: URL
    var manifest: CustomWidgetManifest?
    var problem: String?
    /// Changes whenever a file in the folder does, so runners restart.
    var revision = 0

    var name: String { manifest?.name ?? id }
    var symbol: String { manifest?.symbol ?? "square.dashed" }
    var sizes: [WidgetPreset] { manifest?.sizes ?? [.small, .medium, .large] }

    var iconImage: NSImage? {
        guard let icon = manifest?.icon else { return nil }
        return NSImage(contentsOf: folder.appendingPathComponent(icon))
    }

    static func load(_ folder: URL) -> CustomWidgetDefinition {
        let id = folder.lastPathComponent
        let url = folder.appendingPathComponent("widget.json")
        guard let data = try? Data(contentsOf: url) else {
            return CustomWidgetDefinition(id: id, folder: folder, problem: "No widget.json in this folder")
        }
        do {
            return CustomWidgetDefinition(id: id, folder: folder, manifest: try CustomWidgetManifest.parse(data))
        } catch {
            return CustomWidgetDefinition(id: id, folder: folder, problem: "\(error)")
        }
    }
}

// MARK: - The Widgets folder

/// Every widget in the Widgets folder, kept current as files change.
@MainActor
final class CustomWidgets: ObservableObject {
    static let shared = CustomWidgets()

    /// `~/Library/Application Support/Toasty/Widgets` (the Debug app's own
    /// support folder in Debug builds).
    nonisolated static var folder: URL {
        support.appendingPathComponent("Widgets", isDirectory: true)
    }

    /// Toasty's support folder (as `WorkspaceStore.stateURL`'s).
    nonisolated static var support: URL {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Toasty"
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Each widget's private folder for caches and images
    /// (`TOASTY_WIDGET_DATA`), and where its state and log are kept.
    nonisolated static var dataFolder: URL {
        support.appendingPathComponent("WidgetData", isDirectory: true)
    }

    nonisolated static func dataFolder(for id: String) -> URL {
        dataFolder.appendingPathComponent(id, isDirectory: true)
    }

    @Published private(set) var definitions: [CustomWidgetDefinition] = []
    private var stream: FSEventStreamRef?
    private var rescanScheduled = false
    private var changedFolders: Set<String> = []

    private init() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        definitions = Self.scan()
        watch()
    }

    func definition(_ id: String?) -> CustomWidgetDefinition? {
        guard let id else { return nil }
        return definitions.first { $0.id == id }
    }

    /// Read the folder again now (the debug channel, Reload).
    func reload(_ id: String? = nil) {
        if let id { changedFolders.insert(id) } else { changedFolders.formUnion(definitions.map(\.id)) }
        rescan()
    }

    nonisolated static func scan() -> [CustomWidgetDefinition] {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map(CustomWidgetDefinition.load)
    }

    private func rescan() {
        var next = Self.scan()
        for i in next.indices {
            let old = definitions.first { $0.id == next[i].id }
            next[i].revision = (old?.revision ?? 0) + (changedFolders.contains(next[i].id) || old == nil ? 1 : 0)
        }
        changedFolders.removeAll()
        if next != definitions { definitions = next }
    }

    /// FSEvents on the Widgets folder: a save anywhere in a widget's folder
    /// reloads that widget (its caches live elsewhere, so they don't).
    private func watch() {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<CustomWidgets>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let root = CustomWidgets.folder.resolvingSymlinksInPath().path
            let ids = list.prefix(count).compactMap { path -> String? in
                let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
                guard p.hasPrefix(root + "/") else { return nil }
                return p.dropFirst(root.count + 1).split(separator: "/").first.map(String.init)
            }
            MainActor.assumeIsolated { me.changed(ids) }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [Self.folder.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes))
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func changed(_ ids: [String]) {
        changedFolders.formUnion(ids)
        guard !rescanScheduled else { return }
        rescanScheduled = true
        // Editors save in several steps: read once they've settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.rescanScheduled = false
            self?.rescan()
        }
    }
}
