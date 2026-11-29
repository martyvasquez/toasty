import AppKit
import Combine
import Foundation
import Security
import UserNotifications

// MARK: - Running a widget's script

/// Starting a widget's script, shared by the app and `toasty-widget`: in
/// its folder, through `/bin/sh`, and without network access (a macOS
/// sandbox profile) unless it's allowed.
nonisolated enum CustomWidgetProcess {
    /// Most a `once` run may take, and most it may print.
    static let timeout: TimeInterval = 10
    static let outputLimit = 256 * 1024

    /// Denies connections to any address, localhost included (DNS goes
    /// through a system service, so names still resolve and then fail).
    static let offlineProfile = "(version 1)(allow default)(deny network-outbound (remote ip))"

    static func process(folder: URL, run: String, environment: [String: String], network: Bool) -> Process {
        let p = Process()
        let shell = ["/bin/sh", "-c", "exec " + run]
        if network {
            p.executableURL = URL(fileURLWithPath: shell[0])
            p.arguments = Array(shell.dropFirst())
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-p", offlineProfile] + shell
        }
        p.currentDirectoryURL = folder
        p.environment = environment
        return p
    }

    struct Result: Sendable {
        var stdout: Data
        var stderr: Data
        var status: Int32
        var timedOut: Bool
        var tooLong: Bool
        var seconds: Double
        var launchError: String?
    }

    /// Runs it once with `input` on stdin, to the end (or the timeout).
    static func runOnce(folder: URL, run: String, environment: [String: String], network: Bool,
                        input: Data, timeout: TimeInterval = timeout) async -> Result {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: runOnceBlocking(folder: folder, run: run, environment: environment,
                                                       network: network, input: input, timeout: timeout))
            }
        }
    }

    static func runOnceBlocking(folder: URL, run: String, environment: [String: String], network: Bool,
                                input: Data, timeout: TimeInterval = timeout) -> Result {
        let p = process(folder: folder, run: run, environment: environment, network: network)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        let start = Date()
        do { try p.run() } catch {
            return Result(stdout: Data(), stderr: Data(), status: -1, timedOut: false, tooLong: false, seconds: 0,
                          launchError: error.localizedDescription)
        }
        // Its input, then end of input (a script that doesn't read it is fine).
        DispatchQueue.global().async {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        let box = Collected()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            let h = stdout.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                let over = box.with { c -> Bool in
                    if c.out.count + chunk.count > outputLimit { c.tooLong = true } else { c.out.append(chunk) }
                    return c.tooLong
                }
                if over { p.terminate(); break }
            }
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            box.with { $0.err = data.suffix(64 * 1024) }
            group.leave()
        }
        var timedOut = false
        if group.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            p.terminate()
            if group.wait(timeout: .now() + 1) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
        group.wait()
        let c = box.with { $0 }
        return Result(stdout: c.out, stderr: c.err, status: p.terminationStatus, timedOut: timedOut, tooLong: c.tooLong,
                      seconds: Date().timeIntervalSince(start))
    }

    /// What a run printed, filled in from reading threads.
    final class Collected: @unchecked Sendable {
        struct Values { var out = Data(); var err = Data(); var tooLong = false }
        private var values = Values()
        private let lock = NSLock()
        func with<T>(_ body: (inout Values) -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body(&values)
        }
    }

    /// The variables every run gets on top of the user's environment.
    static func environment(base: [String: String], widget id: String, folder: URL, workspace: String?,
                            size: String, secrets: [String: String]) -> [String: String] {
        var env = base
        let data = CustomWidgets.dataFolder(for: id)
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        env["TOASTY_WIDGET_DIR"] = folder.path
        env["TOASTY_WIDGET_DATA"] = data.path
        env["TOASTY_WORKSPACE"] = workspace ?? ""
        env["TOASTY_SIZE"] = size
        // Python prints at once instead of holding lines in a buffer.
        env["PYTHONUNBUFFERED"] = "1"
        for (k, v) in secrets { env["TOASTY_SECRET_" + k.uppercased().replacingOccurrences(of: "-", with: "_")] = v }
        return env
    }
}

// MARK: - Saved state, permissions and secrets

/// What scripts hand back in `state`, kept per widget on screen, across
/// launches.
@MainActor
final class CustomWidgetState {
    static let shared = CustomWidgetState()
    private var values: [String: JSONValue] = [:]
    private var saveScheduled = false
    private static var url: URL { CustomWidgets.dataFolder.appendingPathComponent("state.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.url),
           let saved = try? JSONDecoder().decode([String: JSONValue].self, from: data) { values = saved }
    }

    func get(_ instance: UUID) -> JSONValue { values[instance.uuidString] ?? .object([:]) }

    func set(_ value: JSONValue, for instance: UUID) {
        guard values[instance.uuidString] != value else { return }
        values[instance.uuidString] = value
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            saveScheduled = false
            try? FileManager.default.createDirectory(at: CustomWidgets.dataFolder, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(values) { try? data.write(to: Self.url, options: .atomic) }
        }
    }

    func forget(_ instance: UUID) { values[instance.uuidString] = nil }
}

/// Which widgets may use the internet: asked once per widget.
@MainActor
final class CustomWidgetPermissions: ObservableObject {
    static let shared = CustomWidgetPermissions()
    private let key = "CustomWidgetInternet"
    @Published private(set) var decisions: [String: Bool]
    private var asking: Set<String> = []

    private init() {
        decisions = UserDefaults.standard.dictionary(forKey: key) as? [String: Bool] ?? [:]
    }

    func allowed(_ id: String) -> Bool? { decisions[id] }

    func set(_ id: String, allowed: Bool?) {
        decisions[id] = allowed
        UserDefaults.standard.set(decisions, forKey: key)
    }

    /// Asks, once, whether this widget may use the internet.
    func ask(_ definition: CustomWidgetDefinition) {
        guard decisions[definition.id] == nil, asking.insert(definition.id).inserted else { return }
        let alert = NSAlert()
        alert.messageText = "\u{201C}\(definition.name)\u{201D} wants to use the internet"
        alert.informativeText = (definition.manifest?.internetReason.map { $0 + "\n\n" } ?? "")
            + "It's a widget in your Widgets folder. You can change this later in the widget's menu while editing widgets."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")
        let done = { [weak self] (r: NSApplication.ModalResponse) in
            guard let self else { return }
            asking.remove(definition.id)
            // Only a button decides (a sheet ended by quitting doesn't).
            guard r == .alertFirstButtonReturn || r == .alertSecondButtonReturn else { return }
            set(definition.id, allowed: r == .alertFirstButtonReturn)
        }
        if let window = Self.window {
            alert.beginSheetModal(for: window, completionHandler: done)
        } else {
            // No window yet: ask once one is there.
            asking.remove(definition.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.ask(definition) }
        }
    }

    /// Toasty's window, in front or not (`mainWindow` is nil while another app is active).
    static var window: NSWindow? {
        NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain && $0.attachedSheet == nil }
    }
}

/// `secret` options, in the Keychain.
nonisolated enum CustomWidgetSecrets {
    private static let service = "Toasty Widget Secret"

    private static func account(_ widget: String, _ instance: UUID, _ option: String) -> String {
        "\(widget)/\(instance.uuidString)/\(option)"
    }

    static func get(_ widget: String, _ instance: UUID, _ option: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account(widget, instance, option),
                                kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func set(_ value: String, _ widget: String, _ instance: UUID, _ option: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account(widget, instance, option)]
        SecItemDelete(q as CFDictionary)
        guard !value.isEmpty else { return }
        var add = q
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - The log

/// A widget's log, in its data folder: every input, output and stderr line.
nonisolated enum CustomWidgetLog {
    static func url(_ id: String) -> URL { CustomWidgets.dataFolder(for: id).appendingPathComponent("widget.log") }

    static func write(_ id: String, _ kind: String, _ text: String) {
        let url = url(id)
        let line = "[\(CustomWidgetEvents.iso(Date()))] \(kind): \(text.count > 4000 ? text.prefix(4000) + "…" : text)\n"
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
            let old = url.deletingPathExtension().appendingPathExtension("old.log")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: url, to: old)
        }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}

// MARK: - One widget on screen

/// One custom widget on screen in one workspace: starts its script, sends
/// it events, and holds what it last drew.
@MainActor
final class CustomWidgetRunner: ObservableObject {
    let instance: UUID
    let widgetID: String
    weak var workspace: Workspace?
    /// The widget as last drawn (its size and options).
    private(set) var item: WidgetItem

    @Published private(set) var output: CustomWidgetOutput?
    /// What's wrong, shown in the tile (the last view stays under it).
    @Published private(set) var problem: String?
    /// A live script that crashed too often, waiting for Retry.
    @Published private(set) var halted = false

    private(set) var visible = false
    /// Views showing it now (SwiftUI may show the new one before hiding the old).
    var appearances = 0
    /// The gallery's preview (kept when it's not on any space).
    var isPreview = false
    private var revision = -1
    /// The widget's files as this runner last started them.
    var loadedRevision: Int? { revision < 0 ? nil : revision }
    private var tick = 0
    private var timer: Timer?
    private var watcher: FolderWatch?
    // `once`: one run at a time; the latest event waits for it.
    private var runningOnce = false
    private var pendingEvent: [String: Any]?
    // `live`
    private var live: Process?
    private var liveInput: FileHandle?
    private var liveStarted: Date?
    private var crashes = 0
    private var restartWork: DispatchWorkItem?
    private var stopWork: DispatchWorkItem?
    private var lineBuffer = Data()
    private var baseEnvironment: [String: String]?

    init(instance: UUID, widgetID: String, item: WidgetItem, workspace: Workspace?) {
        self.instance = instance
        self.widgetID = widgetID
        self.item = item
        self.workspace = workspace
    }

    var definition: CustomWidgetDefinition? { CustomWidgets.shared.definition(widgetID) }
    private var manifest: CustomWidgetManifest? { definition?.manifest }

    // MARK: Showing and hiding

    func shown(reason: String) {
        stopWork?.cancel()
        let wasVisible = visible
        visible = true
        guard let definition else { problem = "No widget named \u{201C}\(widgetID)\u{201D} in the Widgets folder"; return }
        if let p = definition.problem { problem = p; return }
        if revision != definition.revision {
            revision = definition.revision
            if live != nil { stopLive() }
        }
        startTimer()
        startWatching()
        if manifest?.internet == true, CustomWidgetPermissions.shared.allowed(widgetID) == nil {
            CustomWidgetPermissions.shared.ask(definition)
        }
        if !wasVisible || live == nil { deliver(["type": "widget.shown", "reason": reason]) }
    }

    func hidden(reason: String) {
        guard visible else { return }
        visible = false
        timer?.invalidate()
        timer = nil
        watcher = nil
        guard live != nil else { return }
        writeLive(["type": "widget.hidden", "reason": reason])
        let work = DispatchWorkItem { [weak self] in
            guard let self, !visible else { return }
            stopLive()
        }
        stopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// The widget was drawn again: a new size or new options are events.
    func update(item new: WidgetItem, workspace: Workspace) {
        let old = item
        item = new
        self.workspace = workspace
        guard visible else { return }
        if WidgetSize(span: old.span, units: old.units).name != WidgetSize(span: new.span, units: new.units).name
            || old.units != new.units || old.span != new.span {
            let (w, h) = contentSize
            deliver(["type": "widget.resized", "size": sizeName, "width": w, "height": h])
        }
        if old.customOptions != new.customOptions {
            for (k, v) in new.customOptions where old.customOptions[k] != v && !k.hasPrefix("_secret.") {
                deliver(["type": "option.changed", "id": k, "value": v.any])
            }
        }
    }

    /// The widget's files changed: start it again.
    func reload() {
        guard visible else { return }
        guard let definition else {
            stopLive()
            revision = -1
            problem = "No widget named \u{201C}\(widgetID)\u{201D} in the Widgets folder"
            return
        }
        revision = definition.revision
        problem = definition.problem
        halted = false
        crashes = 0
        stopLive()
        timer?.invalidate()
        timer = nil
        startTimer()
        startWatching()
        if definition.problem == nil { deliver(["type": "widget.shown", "reason": "reloaded"]) }
    }

    func retry() {
        halted = false
        crashes = 0
        problem = nil
        deliver(["type": "widget.shown", "reason": "restarted"])
    }

    /// Run Now, from its menu: the timer's event, at once.
    func runNow() { tick += 1; deliver(["type": "timer", "tick": tick]) }

    func stop() {
        visible = false
        timer?.invalidate()
        timer = nil
        watcher = nil
        stopLive()
    }

    // MARK: Events

    /// An event for this widget, if it listens to it.
    func deliver(_ event: [String: Any]) {
        guard visible, let manifest, definition?.problem == nil, !halted,
              let type = event["type"] as? String, manifest.listens(to: type) else { return }
        switch manifest.mode {
        case .live:
            if live == nil { startLive() }
            writeLive(event)
        case .once:
            if runningOnce { pendingEvent = event; return }
            runOnce(event)
        }
    }

    private var sizeName: String { WidgetSize(span: item.span, units: item.units).name }

    /// The room under the header, in points.
    private var contentSize: (Int, Int) {
        (Int(WidgetGrid.width(span: item.span)), Int(WidgetGrid.height(item.units) - WidgetGrid.headerHeight))
    }

    private var network: Bool {
        manifest?.internet == true && CustomWidgetPermissions.shared.allowed(widgetID) == true
    }

    /// Everything a script is told, with `event`.
    func input(_ event: [String: Any]) -> [String: Any] {
        let (w, h) = contentSize
        var options: [String: Any] = [:]
        for o in manifest?.options ?? [] where o.kind != .secret {
            options[o.id] = (item.customOptions[o.id] ?? o.defaultValue).any
        }
        var claude: [String: Any] = ["status": "idle", "model": NSNull(), "contextPercent": NSNull(), "tab": NSNull()]
        if let c = workspace?.selected {
            claude["status"] = !c.requests.isEmpty ? "waiting" : c.phase == .working ? "working" : "idle"
            claude["model"] = c.model ?? NSNull()
            claude["tab"] = ["id": c.id.uuidString, "title": c.title]
            claude.merge(ClaudeEventTap.usage(c)) { _, b in b }
        }
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return [
            "event": event,
            "widget": ["id": widgetID, "instance": instance.uuidString, "size": sizeName, "width": w, "height": h],
            "options": options,
            "state": CustomWidgetState.shared.get(instance).any,
            "workspace": workspace.map { ["name": $0.name, "path": $0.folder, "branch": $0.changes.branch ?? NSNull()] as [String: Any] } ?? NSNull(),
            "claude": claude,
            "appearance": dark ? "dark" : "light",
        ]
    }

    private func environment(_ done: @escaping ([String: String]) -> Void) {
        let finish = { [weak self] (base: [String: String]) in
            guard let self, let definition else { return }
            var secrets: [String: String] = [:]
            for o in manifest?.options ?? [] where o.kind == .secret {
                if let v = CustomWidgetSecrets.get(widgetID, instance, o.id) { secrets[o.id] = v }
            }
            done(CustomWidgetProcess.environment(base: base, widget: widgetID, folder: definition.folder,
                                                 workspace: workspace?.folder, size: sizeName, secrets: secrets))
        }
        if let baseEnvironment { finish(baseEnvironment); return }
        ClaudeEnvironment.lookup { [weak self] found in
            var vars = found.variables
            if vars.isEmpty { vars = ProcessInfo.processInfo.environment }
            self?.baseEnvironment = vars
            finish(vars)
        }
    }

    private func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    // MARK: once

    private func runOnce(_ event: [String: Any]) {
        guard let definition, let manifest else { return }
        runningOnce = true
        let input = json(input(event))
        CustomWidgetLog.write(widgetID, "in", String(decoding: input, as: UTF8.self))
        environment { [weak self] env in
            guard let self else { return }
            let network = network
            Task { @MainActor [weak self] in
                let r = await CustomWidgetProcess.runOnce(folder: definition.folder, run: manifest.run,
                                                          environment: env, network: network, input: input)
                self?.finishedOnce(r)
            }
        }
    }

    private func finishedOnce(_ r: CustomWidgetProcess.Result) {
        runningOnce = false
        let err = String(decoding: r.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !err.isEmpty { CustomWidgetLog.write(widgetID, "stderr", err) }
        if let e = r.launchError {
            problem = "Couldn't start it: \(e)"
        } else if r.timedOut {
            problem = "Took longer than \(Int(CustomWidgetProcess.timeout))s, so it was stopped"
        } else if r.tooLong {
            problem = "Printed more than 256 KB"
        } else if r.stdout.isEmpty {
            problem = r.status == 0 ? "Printed nothing" : "Exited with status \(r.status)" + (err.isEmpty ? "" : ": " + Self.lastLine(err))
        } else {
            CustomWidgetLog.write(widgetID, "out", String(decoding: r.stdout, as: UTF8.self))
            accept(r.stdout)
        }
        if let next = pendingEvent {
            pendingEvent = nil
            runOnce(next)
        }
    }

    /// A view from the script; a bad one shows its error.
    private func accept(_ data: Data) {
        do {
            let out = try CustomWidgetOutput.parse(data)
            if let state = out.state { CustomWidgetState.shared.set(state, for: instance) }
            output = out
            problem = nil
        } catch {
            problem = "\(error)"
            CustomWidgetLog.write(widgetID, "error", "\(error)")
        }
    }

    static func lastLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).last.map(String.init) ?? text
    }

    // MARK: live

    private func startLive() {
        guard live == nil, let definition, let manifest else { return }
        let p = CustomWidgetProcess.process(folder: definition.folder, run: manifest.run, environment: [:], network: network)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        live = p
        liveInput = stdin.fileHandleForWriting
        lineBuffer = Data()
        let id = widgetID
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(chunk, from: p) } }
        }
        stderr.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { h.readabilityHandler = nil; return }
            CustomWidgetLog.write(id, "stderr", String(decoding: chunk, as: UTF8.self).trimmingCharacters(in: .newlines))
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.liveEnded(proc) } }
        }
        environment { [weak self] env in
            guard let self, live === p else { return }
            p.environment = env
            do {
                try p.run()
                liveStarted = Date()
            } catch {
                live = nil
                problem = "Couldn't start it: \(error.localizedDescription)"
            }
        }
    }

    private func writeLive(_ event: [String: Any]) {
        guard let liveInput else { return }
        var line = json(input(event))
        CustomWidgetLog.write(widgetID, "in", String(decoding: line, as: UTF8.self))
        line.append(0x0A)
        // (Writes queue until the process is running.)
        DispatchQueue.global().async { try? liveInput.write(contentsOf: line) }
    }

    private func received(_ chunk: Data, from p: Process) {
        guard live === p else { return }
        if chunk.isEmpty { return }
        lineBuffer.append(chunk)
        if lineBuffer.count > CustomWidgetProcess.outputLimit, lineBuffer.firstIndex(of: 0x0A) == nil {
            problem = "Printed a line longer than 256 KB"
            lineBuffer.removeAll()
            return
        }
        while let nl = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer[lineBuffer.startIndex..<nl]
            lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
            guard !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) else { continue }
            CustomWidgetLog.write(widgetID, "out", String(decoding: line, as: UTF8.self))
            accept(Data(line))
        }
        if let started = liveStarted, Date().timeIntervalSince(started) > 30 { crashes = 0 }
    }

    private func liveEnded(_ p: Process) {
        guard live === p else { return }
        live = nil
        liveInput = nil
        guard visible else { return }
        // It ended while on screen: start it again, more slowly each time.
        crashes += 1
        CustomWidgetLog.write(widgetID, "exit", "status \(p.terminationStatus)")
        if crashes >= 5 {
            halted = true
            problem = "Stopped after crashing 5 times in a row (status \(p.terminationStatus)). See its log."
            return
        }
        let delay = min(60, pow(2, Double(crashes - 1)))
        let work = DispatchWorkItem { [weak self] in
            guard let self, visible, live == nil else { return }
            deliver(["type": "widget.shown", "reason": "restarted"])
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopLive() {
        restartWork?.cancel()
        guard let p = live else { return }
        live = nil
        try? liveInput?.close()
        liveInput = nil
        // Not started yet (still waiting for the environment): nothing to
        // stop, and `terminate()` on a process that never ran raises.
        guard p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if p.isRunning { kill(pid, SIGKILL) } }
    }

    // MARK: Timer and files

    private func startTimer() {
        guard timer == nil, let every = manifest?.every else { return }
        timer = Timer.scheduledTimer(withTimeInterval: every, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.tick += 1
                self.deliver(["type": "timer", "tick": self.tick])
            }
        }
    }

    private func startWatching() {
        guard watcher == nil, let patterns = manifest?.watch, !patterns.isEmpty, let folder = workspace?.folder else { return }
        watcher = FolderWatch(folder: folder, patterns: patterns) { [weak self] paths in
            self?.deliver(["type": "files.changed", "paths": paths])
        }
    }

    // MARK: What its view asks for

    func perform(_ action: [String: Any], value: Any? = nil) {
        if let question = action["confirm"] as? String {
            let alert = NSAlert()
            alert.messageText = question
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            var go = action
            go["confirm"] = nil
            let done = { [weak self] (r: NSApplication.ModalResponse) in
                if r == .alertFirstButtonReturn { self?.perform(go, value: value) }
            }
            if let window = CustomWidgetPermissions.window { alert.beginSheetModal(for: window, completionHandler: done) } else { done(alert.runModal()) }
            return
        }
        if let id = action["id"] as? String {
            deliver(["type": "action", "id": id, "value": value ?? NSNull()])
        }
        if let command = action["run"] as? String, let workspace {
            let t = workspace.newTabTerminal()
            ActionRunner.type(command, into: t.view.terminal)
        }
        if let command = action["shell"] as? String, let definition {
            let network = network
            environment { env in
                Task.detached {
                    let r = await CustomWidgetProcess.runOnce(folder: definition.folder, run: command, environment: env,
                                                              network: network, input: Data(), timeout: 600)
                    let err = String(decoding: r.stderr, as: UTF8.self)
                    if !err.isEmpty { CustomWidgetLog.write(definition.id, "shell", err) }
                }
            }
        }
        if let target = action["open"] as? String {
            if let url = URL(string: target), url.scheme != nil {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.open(resolve(target))
            }
        }
        if let path = action["show"] as? String, let workspace {
            workspace.viewedFile = resolve(path)
        }
        if let text = action["compose"] as? String, let c = workspace?.selected {
            c.draft = text
            if action["send"] as? Bool == true { c.submit() } else { c.focusComposer() }
        }
        if let text = action["copy"] as? String {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        if let text = action["notify"] as? String {
            CustomWidgetNotifier.post(title: definition?.name ?? "Widget", body: text)
        }
    }

    /// A path from a script: absolute, `~`, or in the workspace.
    private func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return URL(fileURLWithPath: workspace?.folder ?? NSHomeDirectory()).appendingPathComponent(expanded)
    }
}

extension WidgetSize {
    /// small, slim, medium or large, as scripts are told.
    var name: String {
        if slim { return "slim" }
        switch kind {
        case .small: return "small"
        case .medium: return "medium"
        case .large: return "large"
        }
    }
}

// MARK: - Every runner

/// The custom widgets on screen, by workspace and widget; and the events
/// that aren't any one conversation's (appearance, git, the workspace).
@MainActor
final class CustomWidgetHost {
    static let shared = CustomWidgetHost()

    private struct Key: Hashable {
        let workspace: UUID
        let widget: UUID
    }

    private var runners: [Key: CustomWidgetRunner] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var appearanceObservation: NSKeyValueObservation?
    private var lastAppearance: String?
    private var gitSignatures: [UUID: String] = [:]
    private var gitWatches: [UUID: AnyCancellable] = [:]
    private var gitPoll: Timer?
    private var launched = false
    private var lastWorkspace: UUID?
    /// Widgets just added in the gallery: their first `widget.shown` says so.
    var added: Set<UUID> = []

    private init() {
        let store = WorkspaceStore.shared
        store.$spaces
            .combineLatest(store.$workspaces)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] spaces, workspaces in self?.prune(spaces: spaces, workspaces: workspaces) }
            .store(in: &cancellables)
        CustomWidgets.shared.$definitions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] defs in self?.definitionsChanged(defs) }
            .store(in: &cancellables)
        CustomWidgetPermissions.shared.$decisions
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.runners.values.forEach { $0.reload() } }
            .store(in: &cancellables)
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] app, _ in
            let dark = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, dark != self.lastAppearance else { return }
                    let first = self.lastAppearance == nil
                    self.lastAppearance = dark
                    if !first { self.post(["type": "appearance.changed", "appearance": dark], workspace: nil) }
                }
            }
        }
    }

    /// Whether any custom widget is on screen (Claude's events cost nothing otherwise).
    var anyRunning: Bool { runners.values.contains { $0.visible } }

    func runner(for item: WidgetItem, in workspace: Workspace) -> CustomWidgetRunner {
        let key = Key(workspace: workspace.id, widget: item.id)
        if let r = runners[key] { return r }
        let r = CustomWidgetRunner(instance: item.id, widgetID: item.custom ?? "", item: item, workspace: workspace)
        runners[key] = r
        return r
    }

    /// Why it's coming on screen, for `widget.shown`.
    func showReason(for item: WidgetItem, in workspace: Workspace) -> String {
        defer { launched = true; lastWorkspace = workspace.id }
        if added.remove(item.id) != nil { return "added" }
        if !launched { return "launched" }
        if let lastWorkspace, lastWorkspace != workspace.id { return "workspaceShown" }
        return "spaceShown"
    }

    func appeared(_ runner: CustomWidgetRunner, item: WidgetItem, workspace: Workspace) {
        runner.appearances += 1
        guard runner.appearances == 1, !runner.visible else { return }
        let switched = lastWorkspace != nil && lastWorkspace != workspace.id
        runner.shown(reason: showReason(for: item, in: workspace))
        if switched {
            runner.deliver(["type": "workspace.changed", "name": workspace.name, "path": workspace.folder,
                            "branch": workspace.changes.branch ?? NSNull()])
        }
        watchGit(workspace)
    }

    func disappeared(_ runner: CustomWidgetRunner) {
        runner.appearances = max(0, runner.appearances - 1)
        guard runner.appearances == 0 else { return }
        // Hidden only if no other view shows it once this update settles.
        DispatchQueue.main.async {
            guard runner.appearances == 0 else { return }
            let switching = WorkspaceStore.shared.active?.id != runner.workspace?.id
            runner.hidden(reason: switching ? "workspaceHidden" : "spaceHidden")
        }
    }

    /// An event for the widgets showing `workspace` (nil: all of them).
    func post(_ event: [String: Any], workspace: UUID?) {
        for (key, r) in runners where r.visible && (workspace == nil || key.workspace == workspace) {
            r.deliver(event)
        }
    }

    /// The runner showing this widget in the active workspace (the debug channel).
    func runner(widget: UUID) -> CustomWidgetRunner? {
        runners.first { $0.key.widget == widget && $0.key.workspace == WorkspaceStore.shared.activeID }?.value
    }

    var visibleRunners: [CustomWidgetRunner] { runners.values.filter(\.visible) }

    private func definitionsChanged(_ defs: [CustomWidgetDefinition]) {
        let revisions = Dictionary(defs.map { ($0.id, $0.revision) }, uniquingKeysWith: { a, _ in a })
        for r in runners.values where r.visible && r.loadedRevision != revisions[r.widgetID] {
            r.reload()
        }
    }

    private func prune(spaces: [WidgetSpace], workspaces: [Workspace]) {
        let widgets = Set(spaces.flatMap(\.widgets).filter { $0.kind == .custom }.map(\.id))
        let open = Set(workspaces.map(\.id))
        for (key, r) in runners where !widgets.contains(key.widget) || !open.contains(key.workspace) {
            // (The gallery's preview isn't on any space.)
            guard !r.isPreview else { continue }
            runners[key] = nil
            r.stop()
            if !widgets.contains(key.widget) { CustomWidgetState.shared.forget(key.widget) }
        }
    }

    // MARK: git.changed

    /// Posts `git.changed` for a workspace whose git state moved, and keeps
    /// it fresh while a widget listening for it is on screen.
    private func watchGit(_ workspace: Workspace) {
        guard gitWatches[workspace.id] == nil else { return }
        let changes = workspace.changes
        let id = workspace.id
        gitWatches[id] = changes.objectWillChange
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self, weak workspace] _ in
                guard let self, let workspace else { return }
                gitChanged(workspace)
            }
        if gitPoll == nil {
            gitPoll = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pollGit() }
            }
        }
    }

    private func pollGit() {
        guard NSApp.isActive else { return }
        let listening = runners.filter { $0.value.visible && $0.value.definition?.manifest?.listens(to: "git.changed") == true }
        for w in Set(listening.compactMap { $0.value.workspace }.map(ObjectIdentifier.init)).compactMap({ id in
            listening.values.first { $0.workspace.map(ObjectIdentifier.init) == id }?.workspace
        }) {
            w.changes.refresh()
        }
    }

    private func gitChanged(_ workspace: Workspace) {
        let c = workspace.changes
        guard c.state == .loaded else { return }
        let signature = "\(c.branch ?? "")|\(c.files.map { "\($0.path)\($0.status.rawValue)\($0.added ?? -1)\($0.removed ?? -1)" })|\(c.ahead)|\(c.behind)|\(c.unpushedCount)"
        guard gitSignatures[workspace.id] != signature else { return }
        let first = gitSignatures[workspace.id] == nil
        gitSignatures[workspace.id] = signature
        guard !first else { return }
        let folder = workspace.folder
        let id = workspace.id
        let branch = c.branch, changed = c.files.count, ahead = c.ahead, behind = c.behind
        Task {
            let last = await Task.detached { Self.lastCommit(in: folder) }.value
            let event: [String: Any] = ["type": "git.changed", "branch": branch ?? NSNull(), "changed": changed,
                                        "ahead": ahead, "behind": behind,
                                        "lastCommit": last.map { ["hash": $0.hash, "subject": $0.subject, "date": $0.date] } ?? NSNull()]
            CustomWidgetHost.shared.post(event, workspace: id)
        }
    }

    nonisolated static func lastCommit(in folder: String) -> (hash: String, subject: String, date: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", folder, "log", "-1", "--format=%h%x00%s%x00%cI"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let parts = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines).components(separatedBy: "\u{0}")
        guard p.terminationStatus == 0, parts.count == 3 else { return nil }
        return (parts[0], parts[1], parts[2])
    }

    // MARK: The gallery's preview

    /// The gallery's live preview of a widget, its own runner.
    func previewRunner(widgetID: String, preset: WidgetPreset, in workspace: Workspace) -> CustomWidgetRunner {
        var item = WidgetItem(kind: .custom, span: preset.span, units: preset.units)
        item.custom = widgetID
        let key = Key(workspace: workspace.id, widget: Self.previewID(widgetID, preset))
        item.id = key.widget
        if let r = runners[key] { return r }
        let r = CustomWidgetRunner(instance: key.widget, widgetID: widgetID, item: item, workspace: workspace)
        r.isPreview = true
        runners[key] = r
        return r
    }

    /// A stable id per widget and size, so a preview keeps its state.
    static func previewID(_ widgetID: String, _ preset: WidgetPreset) -> UUID {
        var bytes = Array("\(widgetID)/\(preset.rawValue)".utf8)
        var hash = [UInt8](repeating: 0, count: 16)
        for (i, b) in bytes.enumerated() { hash[i % 16] = hash[i % 16] &* 31 &+ b }
        bytes = hash
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], 0x40 | (bytes[6] & 0x0F), bytes[7],
                           0x80 | (bytes[8] & 0x3F), bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: - Watching files

/// FSEvents on a workspace folder, for `watch`: the paths (relative to the
/// folder) that changed and match a pattern.
@MainActor
final class FolderWatch {
    nonisolated(unsafe) private var stream: FSEventStreamRef?
    private let folder: String
    private let patterns: [String]
    private let changed: ([String]) -> Void

    init(folder: String, patterns: [String], changed: @escaping ([String]) -> Void) {
        self.folder = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        self.patterns = patterns
        self.changed = changed
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatch>.fromOpaque(info).takeUnretainedValue()
            let list = Array((unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []).prefix(count))
            MainActor.assumeIsolated { me.received(list) }
        }
        guard let s = FSEventStreamCreate(nil, callback, &context, [folder] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes))
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    private func received(_ paths: [String]) {
        let matched = paths.compactMap { path -> String? in
            let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard p.hasPrefix(folder + "/") else { return nil }
            let rel = String(p.dropFirst(folder.count + 1))
            return Self.matches(rel, patterns) ? rel : nil
        }
        let unique = Array(Set(matched)).sorted()
        if !unique.isEmpty { changed(unique) }
    }

    /// A glob against the path, or against the file's name for a pattern
    /// without a slash ("*.log" matches "storage/logs/laravel.log").
    nonisolated static func matches(_ path: String, _ patterns: [String]) -> Bool {
        patterns.contains { pattern in
            if fnmatch(pattern, path, 0) == 0 { return true }
            if !pattern.contains("/") { return fnmatch(pattern, (path as NSString).lastPathComponent, 0) == 0 }
            return fnmatch(pattern, path, FNM_LEADING_DIR) == 0
        }
    }
}

// MARK: - Notifications

@MainActor
enum CustomWidgetNotifier {
    static func post(title: String, body: String) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = String(body.prefix(300))
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}
