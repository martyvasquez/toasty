import AppKit
import SwiftUI

// MARK: - `toasty-widget`
//
// The command agents (and people) use to build widgets without guessing:
// the format, the events, and running, checking and drawing a widget with
// Toasty's own renderer. It's the Toasty binary started with
// `--widget-tool`; main.swift hands over before the app starts.

@MainActor
enum CustomWidgetTool {
    static func main(_ args: [String]) -> Int32 {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let name = CustomWidgetSetup.toolName
        guard let command = args.first else { print(help(name)); return 0 }
        let rest = Array(args.dropFirst())
        switch command {
        case "help", "-h", "--help": print(help(name)); return 0
        case "schema": print(schema); return 0
        case "docs": print(docs); return 0
        case "events": return events(rest)
        case "run": return run(rest)
        case "check": return check(rest)
        case "render": return render(rest)
        case "list":
            for d in CustomWidgets.scan() { print("\(d.id)\t\(d.problem.map { "✗ " + $0 } ?? d.name)") }
            return 0
        case "folder": print(CustomWidgets.folder.path); return 0
        default:
            err("\(name): unknown command \"\(command)\". `\(name) help` lists them.")
            return 2
        }
    }

    static func help(_ name: String) -> String {
        """
        \(name): build Toasty widgets.

          \(name) docs                     The format: manifest, input, output, blocks, actions
          \(name) schema                   JSON Schema for widget.json and for views
          \(name) events [type] [--json]   Every event, with the exact JSON a script receives
          \(name) run <folder> [options]   Run the script once with a realistic input; print its output
          \(name) check <folder>           Validate, and run at every size with every event it listens to
          \(name) render <folder> [options] Draw it with Toasty's renderer to PNGs (light and dark)
          \(name) list                     The widgets in the Widgets folder
          \(name) folder                   Where widgets live

        run and render take:
          --event <type>        The event to send (default widget.shown); --event-json '{…}' for your own
          --size <size>         small, slim, medium or large (render: also all; default all)
          --appearance <a>      light, dark or both (render; default both)
          --state '{…}'         The saved state it gets
          --options '{…}'       Option values
          --workspace <path>    The workspace folder (default: the current folder)
          --offline             As if it weren't allowed the internet
          --out <folder>        Where render writes its PNGs (default: the widget's data folder)

        <folder> is a widget's folder, or the name of one in the Widgets folder:
          \(CustomWidgets.folder.path)
        """
    }

    // MARK: Arguments

    struct Options {
        var folder: URL?
        var event: [String: Any] = ["type": "widget.shown", "reason": "launched"]
        var sizes: [WidgetPreset]?
        var appearances = ["light", "dark"]
        var state: Any = [String: Any]()
        var options: [String: Any] = [:]
        var workspace = FileManager.default.currentDirectoryPath
        var offline = false
        var out: URL?
        var json = false
        var positional: [String] = []
    }

    static func parse(_ args: [String]) -> Options? {
        var o = Options()
        var i = 0
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        func object(_ s: String?) -> Any? { s.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--event":
                guard let t = next(), let e = CustomWidgetEvents.example(t) else { err("Unknown event. `events` lists them."); return nil }
                o.event = e
            case "--event-json":
                guard let e = object(next()) as? [String: Any], e["type"] is String else { err("--event-json needs an object with a \"type\""); return nil }
                o.event = e
            case "--size":
                guard let s = next() else { return nil }
                if s == "all" { o.sizes = nil } else {
                    guard let p = WidgetPreset(rawValue: s) else { err("--size is small, slim, medium, large or all"); return nil }
                    o.sizes = [p]
                }
            case "--appearance":
                guard let s = next(), ["light", "dark", "both"].contains(s) else { err("--appearance is light, dark or both"); return nil }
                o.appearances = s == "both" ? ["light", "dark"] : [s]
            case "--state":
                guard let s = object(next()) else { err("--state needs JSON"); return nil }
                o.state = s
            case "--options":
                guard let s = object(next()) as? [String: Any] else { err("--options needs a JSON object"); return nil }
                o.options = s
            case "--workspace":
                guard let s = next() else { return nil }
                o.workspace = URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL.path
            case "--offline": o.offline = true
            case "--json": o.json = true
            case "--out":
                guard let s = next() else { return nil }
                o.out = URL(fileURLWithPath: (s as NSString).expandingTildeInPath)
            default:
                o.positional.append(a)
            }
            i += 1
        }
        if let f = o.positional.first {
            let direct = URL(fileURLWithPath: (f as NSString).expandingTildeInPath).standardizedFileURL
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), isDir.boolValue {
                o.folder = direct
            } else {
                o.folder = CustomWidgets.folder.appendingPathComponent(f)
            }
        }
        return o
    }

    static func err(_ s: String) {
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }

    static func load(_ o: Options) -> CustomWidgetDefinition? {
        guard let folder = o.folder else { err("Which widget? Give its folder."); return nil }
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("widget.json").path) else {
            err("No widget.json in \(folder.path)")
            return nil
        }
        let d = CustomWidgetDefinition.load(folder)
        if let p = d.problem { err("✗ \(p)"); return nil }
        return d
    }

    // MARK: Input, as the app builds it

    static func input(_ d: CustomWidgetDefinition, event: [String: Any], preset: WidgetPreset, o: Options,
                      appearance: String = "dark") -> [String: Any] {
        let manifest = d.manifest!
        var options: [String: Any] = [:]
        for opt in manifest.options where opt.kind != .secret { options[opt.id] = o.options[opt.id] ?? opt.defaultValue.any }
        let width = Int(WidgetGrid.width(span: preset.span)), height = Int(WidgetGrid.height(preset.units) - WidgetGrid.headerHeight)
        let branch = git(["rev-parse", "--abbrev-ref", "HEAD"], in: o.workspace)
        return [
            "event": event,
            "widget": ["id": d.id, "instance": "00000000-0000-4000-8000-000000000000", "size": preset.rawValue,
                       "width": width, "height": height],
            "options": options,
            "state": o.state,
            "workspace": ["name": (o.workspace as NSString).lastPathComponent, "path": o.workspace, "branch": branch.map { $0 as Any } ?? NSNull()],
            "claude": ["status": "idle", "model": "claude-opus-5-5", "contextPercent": 41, "sessionPercent": 23,
                       "weekPercent": 61, "tab": ["id": "00000000-0000-4000-8000-000000000001", "title": "Example conversation"]],
            "appearance": appearance,
        ]
    }

    static func git(_ args: [String], in folder: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-C", folder] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return p.terminationStatus == 0 && !s.isEmpty ? s : nil
    }

    static func environment(_ d: CustomWidgetDefinition, preset: WidgetPreset, o: Options) -> [String: String] {
        CustomWidgetProcess.environment(base: ProcessInfo.processInfo.environment, widget: d.id, folder: d.folder,
                                        workspace: o.workspace, size: preset.rawValue, secrets: [:])
    }

    /// One answer from the script: a `once` run, or a `live` script's
    /// first line (or its line after the last of `events`).
    struct Answer {
        var output: Data?
        var stderr: String
        var seconds: Double
        var problem: String?
    }

    static func ask(_ d: CustomWidgetDefinition, events: [[String: Any]], preset: WidgetPreset, o: Options,
                    appearance: String = "dark") -> Answer {
        let manifest = d.manifest!
        let network = manifest.internet && !o.offline
        let env = environment(d, preset: preset, o: o)
        let inputs = events.map { json(input(d, event: $0, preset: preset, o: o, appearance: appearance)) }
        if manifest.mode == .once {
            var last = Answer(output: nil, stderr: "", seconds: 0)
            for input in inputs {
                let r = CustomWidgetProcess.runOnceBlocking(folder: d.folder, run: manifest.run, environment: env,
                                                            network: network, input: input)
                last = Answer(output: r.stdout, stderr: String(decoding: r.stderr, as: UTF8.self), seconds: r.seconds)
                if let e = r.launchError { last.problem = "Couldn't start it: \(e)" }
                else if r.timedOut { last.problem = "Took longer than \(Int(CustomWidgetProcess.timeout))s" }
                else if r.tooLong { last.problem = "Printed more than 256 KB" }
                else if r.stdout.isEmpty { last.problem = r.status == 0 ? "Printed nothing" : "Exited with status \(r.status)" }
                if last.problem != nil { return last }
            }
            return last
        }
        return askLive(d, inputs: inputs, env: env, network: network)
    }

    static func askLive(_ d: CustomWidgetDefinition, inputs: [Data], env: [String: String], network: Bool) -> Answer {
        let p = CustomWidgetProcess.process(folder: d.folder, run: d.manifest!.run, environment: env, network: network)
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        let start = Date()
        do { try p.run() } catch { return Answer(output: nil, stderr: "", seconds: 0, problem: "Couldn't start it: \(error.localizedDescription)") }
        defer {
            p.terminate()
            p.waitUntilExit()
        }
        let box = CustomWidgetProcess.Collected()
        stderr.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { box.with { $0.err.append(d) } }
        }
        var errText: String { String(decoding: box.with { $0.err }, as: UTF8.self) }
        var buffer = Data()
        var lastLine: Data?
        let incoming = CustomWidgetProcess.Collected()
        stdout.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { incoming.with { $0.out.append(d) } }
        }
        func take() -> Data { incoming.with { c in defer { c.out = Data() }; return c.out } }
        for (i, input) in inputs.enumerated() {
            var line = input
            line.append(0x0A)
            try? stdin.fileHandleForWriting.write(contentsOf: line)
            // Its answer to this event: the first line it prints after it
            // (the first event must get one; later ones may not answer).
            let deadline = Date().addingTimeInterval(i == 0 ? CustomWidgetProcess.timeout : 2)
            var got: Data?
            while got == nil, Date() < deadline {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    got = buffer[buffer.startIndex..<nl]
                    buffer.removeSubrange(buffer.startIndex...nl)
                    if got!.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) { got = nil }
                    continue
                }
                let chunk = take()
                if chunk.isEmpty {
                    if !p.isRunning { break }
                    Thread.sleep(forTimeInterval: 0.02)
                } else {
                    buffer.append(chunk)
                }
            }
            if let got { lastLine = got }
            else if i == 0 {
                return Answer(output: nil, stderr: errText, seconds: Date().timeIntervalSince(start),
                              problem: p.isRunning ? "Printed no line within \(Int(CustomWidgetProcess.timeout))s of widget.shown (flush after each line)"
                                                   : "Exited with status \(p.terminationStatus) before printing a view")
            }
        }
        return Answer(output: lastLine, stderr: errText, seconds: Date().timeIntervalSince(start))
    }

    static func json(_ o: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes])) ?? Data()
    }

    static func pretty(_ data: Data) -> String {
        guard let o = try? JSONSerialization.jsonObject(with: data),
              let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return String(decoding: data, as: UTF8.self) }
        return String(decoding: d, as: UTF8.self)
    }

    // MARK: Commands

    static func events(_ args: [String]) -> Int32 {
        let o = parse(args) ?? Options()
        var list = CustomWidgetEvents.catalog
        if let t = o.positional.first { list = list.filter { $0.type == t || ($0.type.hasPrefix(t.replacingOccurrences(of: "*", with: ""))) } }
        if o.json {
            let out = list.map { e -> [String: Any] in
                ["type": e.type, "group": e.group, "when": e.when,
                 "examples": e.examples.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }]
            }
            print(String(decoding: (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self))
            return 0
        }
        print("""
        Every input carries an `event`. A live widget gets every event; a once widget always
        gets widget.shown, timer, action and option.changed, and the others only if listed in
        "on" (wildcards work: "claude.*"). Claude's events carry "tab": {id, title}, the
        conversation they're from, and are for the workspace the widget is showing.

        """)
        var group = ""
        for e in list {
            if e.group != group { group = e.group; print("## \(group)\n") }
            print("\(e.type)\n  \(e.when)")
            for x in e.examples { print("  \(x)") }
            print("")
        }
        return 0
    }

    static func run(_ args: [String]) -> Int32 {
        guard let o = parse(args), let d = load(o) else { return 1 }
        let preset = o.sizes?.first ?? (d.sizes.contains(.medium) ? .medium : d.sizes[0])
        let a = ask(d, events: [o.event], preset: preset, o: o)
        if !a.stderr.isEmpty { err("stderr:\n" + a.stderr.trimmingCharacters(in: .newlines)) }
        if let p = a.problem { err("✗ \(p)"); return 1 }
        guard let out = a.output else { return 1 }
        print(pretty(out))
        do { _ = try CustomWidgetOutput.parse(out) } catch { err("✗ \(error)"); return 1 }
        err(String(format: "✓ valid view, %.2fs", a.seconds))
        return 0
    }

    static func check(_ args: [String]) -> Int32 {
        guard let o = parse(args), let folder = o.folder else { err("Which widget? Give its folder."); return 1 }
        let d = CustomWidgetDefinition.load(folder)
        guard let manifest = d.manifest else { print("✗ widget.json: \(d.problem ?? "missing")"); return 1 }
        print("✓ widget.json: \(manifest.name), \(manifest.mode.rawValue), sizes \(manifest.sizes.map(\.rawValue).joined(separator: ", "))")
        var failures = 0
        let fm = FileManager.default
        let first = manifest.run.split(separator: " ").first.map(String.init) ?? ""
        if first.hasPrefix("./") || first.hasPrefix("/") {
            let path = first.hasPrefix("/") ? first : folder.appendingPathComponent(String(first.dropFirst(2))).path
            if !fm.fileExists(atPath: path) { print("✗ run: \(first) doesn't exist"); failures += 1 }
            else if !fm.isExecutableFile(atPath: path) { print("✗ run: \(first) isn't executable (chmod +x \(first))"); failures += 1 }
        }
        if !fm.fileExists(atPath: folder.appendingPathComponent("README.md").path) {
            print("! no README.md (say what it shows and what it needs)")
        }
        if let icon = manifest.icon, NSImage(contentsOf: folder.appendingPathComponent(icon)) == nil {
            print("✗ icon: can't read \(icon)"); failures += 1
        }
        guard failures == 0 else { return 1 }
        // The events it hears, each once.
        var types = ["widget.shown", "timer", "option.changed", "widget.resized"]
        for t in CustomWidgetEvents.catalog.map(\.type) where manifest.listens(to: t) && !types.contains(t) && t != "action" {
            types.append(t)
        }
        let events = types.compactMap(CustomWidgetEvents.example)
        let networks = manifest.internet ? [false, true] : [false]
        for preset in manifest.sizes {
            for offline in networks.map({ !$0 }) {
                var opts = o
                opts.offline = offline
                let label = "\(preset.rawValue)\(manifest.internet ? (offline ? ", offline" : ", online") : "")"
                if manifest.mode == .live {
                    let a = ask(d, events: events, preset: preset, o: opts)
                    failures += report(label + ", \(events.count) events", a)
                } else {
                    var worst = 0.0
                    var bad = 0
                    for e in events {
                        let a = ask(d, events: [e], preset: preset, o: opts)
                        worst = max(worst, a.seconds)
                        let f = report("\(label), \(e["type"] as? String ?? "")", a, quiet: true)
                        bad += f
                    }
                    failures += bad
                    if bad == 0 { print(String(format: "✓ %@: %d events, slowest %.2fs%@", label, events.count, worst, worst > 2 ? " (slow: cache what you can)" : "")) }
                }
            }
        }
        print(failures == 0 ? "✓ All good. Now render it and look." : "✗ \(failures) problem\(failures == 1 ? "" : "s")")
        return failures == 0 ? 0 : 1
    }

    /// Prints a problem (or, unless quiet, success); returns 1 for a problem.
    static func report(_ label: String, _ a: Answer, quiet: Bool = false) -> Int {
        let tail = a.stderr.isEmpty ? "" : "\n    stderr: " + CustomWidgetRunner.lastLine(a.stderr)
        if let p = a.problem { print("✗ \(label): \(p)\(tail)"); return 1 }
        guard let out = a.output else { print("✗ \(label): no output\(tail)"); return 1 }
        do {
            let parsed = try CustomWidgetOutput.parse(out)
            if parsed.view == nil { print("! \(label): no view (only state or badge)") }
        } catch {
            print("✗ \(label): \(error)\(tail)"); return 1
        }
        if !quiet { print(String(format: "✓ %@: %.2fs", label, a.seconds)) }
        return 0
    }

    static func render(_ args: [String]) -> Int32 {
        guard let o = parse(args), let d = load(o) else { return 1 }
        let presets = (o.sizes ?? d.sizes).filter(d.sizes.contains)
        guard !presets.isEmpty else { err("It doesn't offer that size (it offers \(d.sizes.map(\.rawValue).joined(separator: ", ")))"); return 1 }
        let out = o.out ?? CustomWidgets.dataFolder(for: d.id).appendingPathComponent("renders")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failures: Int32 = 0
        for preset in presets {
            for appearance in o.appearances {
                let a = ask(d, events: [o.event], preset: preset, o: o, appearance: appearance)
                var output: CustomWidgetOutput?
                var problem = a.problem
                if problem == nil, let data = a.output {
                    do { output = try CustomWidgetOutput.parse(data) } catch { problem = "\(error)" }
                }
                if let problem { err("✗ \(preset.rawValue) \(appearance): \(problem)"); failures = 1 }
                let url = out.appendingPathComponent("\(d.id)-\(preset.rawValue)-\(appearance).png")
                if let png = draw(d, output: output, problem: problem, preset: preset, dark: appearance == "dark") {
                    try? png.write(to: url)
                    print(url.path)
                } else {
                    err("✗ couldn't draw \(preset.rawValue) \(appearance)")
                    failures = 1
                }
            }
        }
        return failures
    }

    /// The widget as the column draws it, on the page, at 2×.
    static func draw(_ d: CustomWidgetDefinition, output: CustomWidgetOutput?, problem: String?, preset: WidgetPreset, dark: Bool) -> Data? {
        let width = WidgetGrid.width(span: preset.span), height = WidgetGrid.height(preset.units)
        let margin: CGFloat = 16
        let tile = CustomWidgetTile(definition: d, widgetID: d.id, output: output, problem: problem)
            .frame(width: width, height: height, alignment: .top)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            .background(WidgetShellBackground())
            .padding(margin)
            .background(Color.claudeBackground)
            .environment(\.colorScheme, dark ? .dark : .light)
        let size = NSSize(width: width + margin * 2, height: height + margin * 2)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: tile)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        window.setFrameOrigin(NSPoint(x: -10_000, y: -10_000))
        // Let it lay out, and load images.
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        rep.size = size
        window.appearance?.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: rep) }
        window.orderOut(nil)
        return rep.representation(using: .png, properties: [:])
    }

    // MARK: The format, for agents

    static let docs = """
    # Toasty widget format

    ## widget.json
    name (required)        Title in the header and the gallery
    run (required)         Command, run in the widget's folder: "./main.py", "node index.js"
    symbol                 SF Symbol for the header; or icon: a PNG in the folder
    description            One line in the gallery
    sizes                  Any of small, slim, medium, large (default all)
    mode                   "once" (default: run, print, exit) or "live" (keeps running; JSON lines both ways)
    every                  Timer: "5s", "1m", "1h" (at least 1s)
    on                     Events that run a once widget: ["claude.turnEnded", "git.changed"], or "claude.*"
    watch                  Workspace file patterns: ["package.json", "*.log"] → files.changed
    internet               true, or a short reason. Toasty asks the user once; until allowed, networking is off
    options                [{id, type: text|number|toggle|choice|secret, label, placeholder, choices, default}]
    fit                    true: grows and shrinks with its content

    ## Input (stdin)
    {event, widget: {id, instance, size, width, height}, options, state, workspace: {name, path, branch},
     claude: {status: idle|working|waiting, model, contextPercent, sessionPercent, weekPercent, tab: {id, title}},
     appearance: light|dark}
    width/height: points under the header. Environment: TOASTY_WIDGET_DIR, TOASTY_WIDGET_DATA (private folder),
    TOASTY_WORKSPACE, TOASTY_SIZE, TOASTY_SECRET_<ID>. stderr goes to the widget's log.

    ## Output (stdout)
    {"view": <block>, "state": <any JSON kept for next time>, "badge": "3"}
    {"value": {...}} is short for a view holding one value block.

    ## Blocks (a block's main value sits on its own key)
    Layout:  vstack [..], hstack [..], zstack [..] (spacing, align); grid [..] (columns, spacing);
             scroll block-or-list; spacer (min); divider
    text     "words"  style: title|value|headline|body|caption|mono, lines, align, markdown: true
    value    {text, unit, caption, footer}   the Small widgets' big-number glance
    symbol   "sf.symbol.name"  size, weight, effect: pulse|bounce|breathe|wiggle|rotate
    shape    "rect"|"circle"|"capsule"  color (or gradient), corner
    image    "path-in-folder-or-data" | "https://…" | data: base64   fit|fill, corner. PNG, JPEG, GIF, PDF, SVG
    ring     0.72  center: "72%" or {symbol}, color, size, lineWidth
    meter    0.4   label, detail, color
    progress 0.3 (or null: a spinner)  color
    chart    "line"|"area"|"bar"|"point"  points: [3,5,2] or [{x,y}], series: [{name, points, color}], min, max, axes
    rows     [{symbol, title, subtitle, trailing, color, effect, action, help, key}]   the built-in list rows
    chip     "3 failing"  color, symbol
    button   "Title"  symbol, prominent, action (no title: an icon button with help)
    toggle   "Label"  on, action → value true/false
    field    "Placeholder"  action → value: the text, on Return; keep: true keeps the text
    menu     "Label"  items: [..], selected, action → value: the item

    Every block takes: color, background (colour, {"gradient": [..], "angle"}, {"image": path}), padding (n, [v,h], [t,r,b,l]),
    width/height (points or "fill"), corner, opacity, effect, key (animate changes), help (tooltip), action, id (= action {"id"}).
    Colours: primary secondary tertiary accent red orange yellow green teal blue purple pink gray clear, "#RRGGBB", {"light","dark"}.

    ## Actions (on any block, row or control; add "confirm": "Sure?" to ask first)
    {"id": "start"}                 Calls your script back with event {type: "action", id, value}
    {"run": "npm test"}             Runs it in a new terminal tab in the workspace
    {"shell": "say done"}           Runs it silently
    {"open": "https://…" or path}   Opens it
    {"show": "src/app.ts"}          Shows a workspace file in Toasty's viewer
    {"compose": "text", "send": true}  Puts text in the composer (and sends it)
    {"copy": "text"}                Copies it
    {"notify": "Build passed"}      A notification

    ## Sizes (width × height under the 40pt header)
    small 172 × 132, slim 356 × 40, medium 356 × 132, large 356 × 316

    ## Limits
    once: 10 s, 256 KB per view. live: restarted after a crash (1, 2, 4… s), halted after 5 in a row.
    Not on screen: no events; a live script is stopped 2 s after widget.hidden.
    """

    static let schema = #"""
    {
      "$schema": "https://json-schema.org/draft/2020-12/schema",
      "$defs": {
        "manifest": {
          "type": "object",
          "required": ["name", "run"],
          "additionalProperties": false,
          "properties": {
            "name": {"type": "string"},
            "run": {"type": "string"},
            "symbol": {"type": "string", "description": "SF Symbol name"},
            "icon": {"type": "string", "description": "PNG in the widget folder"},
            "description": {"type": "string"},
            "sizes": {"type": "array", "items": {"enum": ["small", "slim", "medium", "large"]}, "minItems": 1},
            "mode": {"enum": ["once", "live"]},
            "every": {"type": ["string", "number"], "pattern": "^[0-9.]+[smh]?$"},
            "on": {"type": "array", "items": {"type": "string"}},
            "watch": {"type": "array", "items": {"type": "string"}},
            "internet": {"type": ["boolean", "string"]},
            "options": {"type": "array", "items": {
              "type": "object", "required": ["id", "type"],
              "properties": {
                "id": {"type": "string"}, "type": {"enum": ["text", "number", "toggle", "choice", "secret"]},
                "label": {"type": "string"}, "placeholder": {"type": "string"},
                "choices": {"type": "array", "items": {"type": "string"}}, "default": {}
              }}},
            "fit": {"type": "boolean"}
          }
        },
        "output": {
          "type": "object",
          "properties": {
            "view": {"$ref": "#/$defs/block"},
            "value": {"$ref": "#/$defs/valueBody"},
            "state": {},
            "badge": {"type": ["string", "number"]}
          }
        },
        "color": {"oneOf": [{"type": "string"}, {"type": "object", "required": ["light", "dark"], "properties": {"light": {"type": "string"}, "dark": {"type": "string"}}}]},
        "action": {
          "type": "object",
          "properties": {
            "id": {"type": "string"}, "run": {"type": "string"}, "shell": {"type": "string"}, "open": {"type": "string"},
            "show": {"type": "string"}, "compose": {"type": "string"}, "send": {"type": "boolean"},
            "copy": {"type": "string"}, "notify": {"type": "string"}, "confirm": {"type": "string"}
          }
        },
        "valueBody": {"oneOf": [{"type": "string"}, {"type": "object", "properties": {"text": {"type": "string"}, "unit": {"type": "string"}, "caption": {"type": "string"}, "footer": {"type": "string"}}}]},
        "common": {
          "type": "object",
          "properties": {
            "color": {"$ref": "#/$defs/color"},
            "background": {"oneOf": [{"$ref": "#/$defs/color"}, {"type": "object", "properties": {"gradient": {"type": "array"}, "angle": {"type": "number"}, "image": {"type": "string"}}}]},
            "padding": {"oneOf": [{"type": "number"}, {"type": "array", "items": {"type": "number"}}]},
            "width": {"oneOf": [{"type": "number"}, {"const": "fill"}]},
            "height": {"oneOf": [{"type": "number"}, {"const": "fill"}]},
            "corner": {"type": "number"}, "opacity": {"type": "number"},
            "effect": {"enum": ["pulse", "bounce", "breathe", "wiggle", "rotate"]},
            "key": {"type": "string"}, "help": {"type": "string"},
            "action": {"$ref": "#/$defs/action"}, "id": {"type": "string"},
            "spacing": {"type": "number"}, "align": {"type": "string"}
          }
        },
        "block": {
          "oneOf": [
            {"type": "string", "description": "Short for {\"text\": …}"},
            {"allOf": [{"$ref": "#/$defs/common"}, {"type": "object", "minProperties": 1, "description": "Exactly one of these keys names the block: vstack hstack zstack grid scroll rows button toggle field menu value ring meter progress chart chip image shape symbol text spacer divider",
              "properties": {
                "vstack": {"type": "array", "items": {"$ref": "#/$defs/block"}},
                "hstack": {"type": "array", "items": {"$ref": "#/$defs/block"}},
                "zstack": {"type": "array", "items": {"$ref": "#/$defs/block"}},
                "grid": {"type": "array", "items": {"$ref": "#/$defs/block"}}, "columns": {"type": "integer"},
                "scroll": {"oneOf": [{"$ref": "#/$defs/block"}, {"type": "array", "items": {"$ref": "#/$defs/block"}}]},
                "spacer": {}, "min": {"type": "number"}, "divider": {},
                "text": {"type": "string"}, "style": {"enum": ["title", "value", "headline", "body", "caption", "mono"]},
                "lines": {"type": "integer"}, "markdown": {"type": "boolean"},
                "value": {"$ref": "#/$defs/valueBody"},
                "symbol": {"type": "string"}, "size": {"type": "number"}, "weight": {"type": "string"},
                "shape": {"enum": ["rect", "circle", "capsule"]},
                "image": {"type": "string"}, "path": {"type": "string"}, "url": {"type": "string"}, "data": {"type": "string"}, "fit": {"enum": ["fit", "fill"]},
                "ring": {"type": "number"}, "center": {}, "lineWidth": {"type": "number"},
                "meter": {"type": "number"}, "label": {"type": "string"}, "detail": {"type": "string"},
                "progress": {"type": ["number", "null"]},
                "chart": {"enum": ["line", "area", "bar", "point"]}, "points": {"type": "array"}, "series": {"type": "array"},
                "min": {"type": "number"}, "max": {"type": "number"}, "axes": {"type": "boolean"},
                "rows": {"type": "array", "items": {"type": "object", "properties": {"symbol": {"type": "string"}, "title": {"type": "string"}, "subtitle": {"type": "string"}, "trailing": {"type": ["string", "number"]}, "color": {"$ref": "#/$defs/color"}, "action": {"$ref": "#/$defs/action"}, "help": {"type": "string"}, "key": {"type": "string"}}}},
                "chip": {"type": "string"},
                "button": {"type": "string"}, "prominent": {"type": "boolean"},
                "toggle": {"type": "string"}, "on": {"type": "boolean"},
                "field": {"type": "string"}, "placeholder": {"type": "string"}, "keep": {"type": "boolean"},
                "menu": {"type": "string"}, "items": {"type": "array"}, "selected": {"type": "string"}
              }}]}
          ]
        }
      },
      "oneOf": [{"$ref": "#/$defs/manifest"}, {"$ref": "#/$defs/output"}]
    }
    """#
}
