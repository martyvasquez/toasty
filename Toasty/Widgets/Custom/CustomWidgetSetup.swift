import CryptoKit
import Foundation

// MARK: - What an agent needs to write a widget
//
// At launch Toasty puts three things where coding agents find them: the
// `toasty-widget` skill in ~/.claude/skills (Claude Code loads it when asked
// for a Toasty widget, here or in a terminal), the same text as AGENTS.md
// and CLAUDE.md in the Widgets folder, and the `toasty-widget` command in
// ~/.local/bin. A file someone has changed is left alone: Toasty only
// rewrites what it wrote last.

nonisolated enum CustomWidgetSetup {
    /// `toasty-widget`, or `toasty-widget-debug` for the Debug app.
    static let toolName = Bundle.main.bundleIdentifier?.hasSuffix(".debug") == true ? "toasty-widget-debug" : "toasty-widget"
    static var toolURL: URL { CommandLineTool.folder.appendingPathComponent(toolName) }
    static var skillURL: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/skills/toasty-widget/SKILL.md")
    }

    static func install() {
        let widgets = CustomWidgets.folder
        try? FileManager.default.createDirectory(at: widgets, withIntermediateDirectories: true)
        write(skill, to: skillURL)
        write(agentNotes, to: widgets.appendingPathComponent("AGENTS.md"))
        write(agentNotes, to: widgets.appendingPathComponent("CLAUDE.md"))
        write(toolScript, to: toolURL, executable: true)
    }

    /// Writes it unless someone changed what Toasty wrote there last.
    private static func write(_ text: String, to url: URL, executable: Bool = false) {
        let key = "CustomWidgetSetup." + url.path
        let defaults = UserDefaults.standard
        let existing = try? Data(contentsOf: url)
        if let existing {
            let mine = defaults.string(forKey: key)
            let hash = digest(existing)
            // Not Toasty's (or edited since): leave it.
            if hash != mine, !(executable && String(decoding: existing, as: UTF8.self).contains(marker)) { return }
            if hash == digest(Data(text.utf8)) { return }
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
            if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
            defaults.set(digest(Data(text.utf8)), forKey: key)
        } catch {}
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let marker = "# Installed by Toasty (toasty-widget)"

    static var toolScript: String {
        let exe = "'" + (Bundle.main.executablePath ?? "").replacingOccurrences(of: "'", with: "'\\''") + "'"
        return """
        #!/bin/sh
        # \(toolName): check, run and render Toasty widgets. `\(toolName) help` for how.
        \(marker); Toasty rewrites it when the app moves.
        exec \(exe) --widget-tool "$@"

        """
    }

    // MARK: The skill

    static let skillDescription = "Build, change or debug a Toasty custom widget (a folder holding widget.json and a script that prints JSON views). Use when the user asks for a Toasty widget, or is working in ~/Library/Application Support/Toasty/Widgets."

    static var skill: String {
        """
        ---
        name: toasty-widget
        description: "\(skillDescription)"
        ---

        \(instructions)
        """
    }

    static var agentNotes: String {
        """
        <!-- Written by Toasty. Edit freely: Toasty won't overwrite a changed copy. -->

        \(instructions)
        """
    }

    static var instructions: String {
        let tool = toolName
        return """
        # Toasty widgets

        A widget is a folder in `\(CustomWidgets.folder.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))/<id>/`
        (id = kebab-case folder name) with `widget.json` and an executable script.
        Toasty reloads it on save.

        ## Workflow
        1. Pin down: the one thing it shows at a glance, the sizes, what updates it
           (timer, events, files), what clicks do, whether it needs the internet.
           Ask only if the glance is unclear; otherwise choose and say what you chose.
        2. Run `\(tool) docs`, `\(tool) schema` and `\(tool) events`. Trust them over memory.
        3. Write `widget.json`, the script and a one-paragraph `README.md`.
        4. Run `\(tool) check <folder>` until it passes.
        5. Run `\(tool) render <folder> --size all --appearance both`, open
           every PNG and fix what looks wrong: clipping, crowding, low contrast,
           empty space, anything that wouldn't sit well beside Toasty's own widgets.
        6. Tell the user it's in the gallery (Edit Widgets ▸ +) under Your Widgets,
           and what it will ask permission for.

        ## Contract
        - stdin: one JSON object (`event`, `widget` with size/width/height,
          `options`, `state`, `workspace`, `claude`, `appearance`).
        - stdout: one JSON object `{ "view": …, "state"?: …, "badge"?: … }`. Nothing
          else on stdout; logs go to stderr.
        - `"mode": "live"`: JSON lines both ways; flush after every line. Print a
          view at once on `widget.shown` (from `state`), then refresh.
        - A `once` run must finish in 10 s. Cache slow results in
          `$TOASTY_WIDGET_DATA` and keep the last good data in `state`.

        ## Structure
        - Entry script `main.<ext>` with a shebang and the executable bit.
        - Keep getting the data apart from drawing it: one `load()` and one
          function per size (`small(data)`, `medium(data)`, `large(data)`).
        - Standard library first. Real dependencies live in the folder
          (`node_modules`, a venv) and `run` points at them. Common CLIs (git, gh,
          curl, jq) are fine; name them in the README.
        - Tokens and keys are `secret` options, read from `TOASTY_SECRET_<ID>`.
          Never write them in files.
        - Never crash on missing data. No internet permission, not a git repo, a
          missing CLI, empty results: each draws a calm one-line view saying so.

        ## Design
        - Match the built-in widgets unless asked not to. Small: one value at a
          glance. Slim: one line. Medium: up to 3 rows. Large: summary, full
          list, at most one row of buttons.
        - Text styles, not font sizes. Named colours: `secondary` for captions,
          `accent` sparingly, `red`/`orange` only for problems. Hex only as a
          light/dark pair for a deliberate palette.
        - Don't repeat the widget's name in its body; the header shows it.
        - Give anything that changes a `key` so it animates instead of jumping.
        - Every clickable thing does something obvious. Commands that deploy,
          delete or publish get `confirm`.
        - Set `internet` only if the script connects, with the reason in plain
          words.

        ## Done when
        - `check` passes, and you have looked at every render, light and dark.
        - It behaves offline, with empty `state`, and outside a git repo.
        - README says what it shows and what it needs.
        """
    }
}
