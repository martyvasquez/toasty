import AppKit
import SwiftUI

/// Offers a newer Claude Code at launch.
///
/// Claude Code updates itself while it runs in a terminal, but not when
/// Toasty runs it, so someone who works in Toasty would stay on an old one
/// and never see the new models it brings. At every launch, once the setup
/// check passes, Toasty asks which version is newest and, when the installed
/// one is behind, a sheet offers to update. Not Now asks again next launch.
/// It's quiet when Claude Code is current, and when there's no answer
/// (offline). Only a Claude Code that's too old for Toasty is required to
/// update; that's `ClaudeSetup`'s.
@MainActor
final class ClaudeUpdate: ObservableObject {
    enum State: Equatable {
        case offered
        case updating
        case updated(String)
        /// Why, as the updater said it.
        case failed(String)
    }

    let path: String
    let installed: String
    let latest: String
    private let command: String
    private let environment: [String: String]
    @Published private(set) var state: State = .offered

    private init(path: String, installed: String, latest: String, command: String, environment: [String: String]) {
        self.path = path
        self.installed = installed
        self.latest = latest
        self.command = command
        self.environment = environment
    }

    // MARK: Where it comes from

    /// Where a `claude` gets its updates: its newest version's address, and
    /// the shell command that installs it.
    struct Source: Equatable {
        let latest: URL
        let command: String
    }

    /// Nil when Toasty can't update it (Nix's, or updates turned off with
    /// Claude Code's DISABLE_UPDATES).
    nonisolated static func source(path: String, homebrewPackage package: String?, brew: String?,
                                   channel: String?, environment: [String: String]) -> Source? {
        if let off = environment["DISABLE_UPDATES"], !["", "0", "false"].contains(off.lowercased()) { return nil }
        if path.hasPrefix("/nix/") { return nil }
        if let package {
            // Homebrew's copy trails Claude Code's own releases: only what
            // Homebrew has can be installed. `brew update` first, or it may
            // not know of it yet.
            guard package.hasPrefix("claude-code"), let brew,
                  let url = URL(string: "https://formulae.brew.sh/api/cask/\(package).json") else { return nil }
            let tool = ClaudeSetup.shellQuoted(brew)
            return Source(latest: url, command: "\(tool) update --quiet && \(tool) upgrade --cask \(package)")
        }
        let channel = channel == "stable" ? "stable" : "latest"
        return Source(latest: URL(string: "https://downloads.claude.ai/claude-code-releases/\(channel)")!,
                      command: "\(ClaudeSetup.shellQuoted(path)) update")
    }

    /// The version in an answer from `Source.latest`: the bare number, or
    /// Homebrew's JSON.
    nonisolated static func version(in data: Data) -> String? {
        var text = String(decoding: data, as: UTF8.self)
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            guard let v = json["version"] as? String else { return nil }
            text = v
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) == nil ? nil : text
    }

    /// `autoUpdatesChannel` in the user's Claude Code settings.
    nonisolated private static func channel() -> String? {
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["autoUpdatesChannel"] as? String
    }

    // MARK: Checking

    /// After the launch's setup check passed, with what it found.
    static func checkAtLaunch(path: String, installed: String, brew: String?) {
        guard !AppDelegate.isRunningTests else { return }
        ClaudeEnvironment.lookup { found in
            Task {
                let source = await Task.detached {
                    Self.source(path: URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix("/nix/") ? "/nix/" : path,
                                homebrewPackage: ClaudeSetup.homebrewPackage(path), brew: brew,
                                channel: channel(), environment: found.variables)
                }.value
                guard let source else { return }
                let request = URLRequest(url: source.latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                guard let (data, response) = try? await URLSession.shared.data(for: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let latest = version(in: data), ClaudeSetup.isOlder(installed, than: latest) else { return }
                present(ClaudeUpdate(path: path, installed: installed, latest: latest,
                                     command: source.command, environment: found.variables))
            }
        }
    }

    // MARK: Updating

    func update() {
        guard state != .updating else { return }
        state = .updating
        let command = command, path = path, environment = environment, installed = installed
        Task {
            let (status, output, version) = await Task.detached(priority: .userInitiated) {
                let (status, output) = Self.run(command, environment: environment)
                return (status, output, ClaudeSetup.version(of: path, environment: environment))
            }.value
            if status == 0, let version, ClaudeSetup.isOlder(installed, than: version) {
                finished(version)
            } else {
                let said = Self.lastLines(output)
                state = .failed(said.isEmpty ? "The update didn't finish. Try again, or run claude update in a terminal." : said)
                // Hidden while it ran: say so.
                Self.present(self)
            }
        }
    }

    private func finished(_ version: String) {
        state = .updated(version)
        // Tabs that started on the old one and haven't been used yet start
        // again on the new one, for its models.
        for workspace in WorkspaceStore.shared.workspaces {
            workspace.conversations.forEach { $0.restartIfUnused() }
        }
        // A beat to see that it worked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { Self.dismiss(self) }
    }

    /// The command in a shell, with its output (both streams) and status.
    /// Stopped after ten minutes.
    nonisolated private static func run(_ command: String, environment: [String: String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", "-c", command]
        p.environment = environment
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 600, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The end of a command's output, without its colors.
    nonisolated static func lastLines(_ output: String, _ count: Int = 4) -> String {
        output.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(count).joined(separator: "\n")
    }

    // MARK: Presenting

    private static var sheet: (window: NSWindow, model: ClaudeUpdate)?

    private static func present(_ model: ClaudeUpdate) {
        guard sheet == nil, let window = AppDelegate.shared.windowController?.window else { return }
        let host = NSHostingController(rootView: ClaudeUpdateView(model: model) { dismiss(model) })
        host.sizingOptions = [.preferredContentSize]
        let panel = NSWindow(contentViewController: host)
        sheet = (panel, model)
        window.beginSheet(panel)
    }

    /// Closes the sheet; an update that's running goes on.
    private static func dismiss(_ model: ClaudeUpdate) {
        guard let open = sheet, open.model === model else { return }
        sheet = nil
        open.window.sheetParent?.endSheet(open.window)
    }

    #if DEBUG
    /// `{"cmd":"claudeUpdate","installed":"2.1.300","command":"sleep 2; false"}`:
    /// the sheet as if that version were installed, updating with that
    /// command (`true` unless given; never the real update). `action`:
    /// "update" or "close" presses its buttons.
    static func installDebug() {
        DebugControl.registerAsync("claudeUpdate") { cmd in
            if let action = cmd["action"] as? String {
                guard let model = sheet?.model else { return ["sheet": false] }
                if action == "update" { model.update() } else if action == "close" { dismiss(model) }
                return ["sheet": sheet != nil, "state": "\(model.state)"]
            }
            let found = await withCheckedContinuation { c in ClaudeEnvironment.lookup { c.resume(returning: $0) } }
            guard let path = found.claude else { return ["error": "no claude"] }
            present(ClaudeUpdate(path: path, installed: cmd["installed"] as? String ?? "2.1.300",
                                 latest: cmd["latest"] as? String ?? "2.1.355",
                                 command: cmd["command"] as? String ?? "true", environment: found.variables))
            return ["sheet": sheet != nil]
        }
    }
    #endif
}

struct ClaudeUpdateView: View {
    @ObservedObject var model: ClaudeUpdate
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.toasty(Theme.Size.title, .semibold))
                Text(detail)
                    .font(.toasty(Theme.Size.meta))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)

            Divider()

            HStack(spacing: 8) {
                switch model.state {
                case .offered:
                    Spacer()
                    Button("Not Now", action: dismiss).keyboardShortcut(.cancelAction)
                    Button("Update") { model.update() }.keyboardShortcut(.defaultAction)
                case .updating:
                    ProgressView().controlSize(.small)
                    Text("Updating…").font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Hide", action: dismiss).keyboardShortcut(.cancelAction)
                case .updated:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Updated").font(.toasty(Theme.Size.meta)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Done", action: dismiss).keyboardShortcut(.defaultAction)
                case .failed:
                    Spacer()
                    Button("Not Now", action: dismiss).keyboardShortcut(.cancelAction)
                    Button("Try Again") { model.update() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        switch model.state {
        case .offered: "Update Claude Code?"
        case .updating: "Updating Claude Code"
        case .updated: "Claude Code Is Up to Date"
        case .failed: "Claude Code Couldn't Update"
        }
    }

    private var detail: String {
        switch model.state {
        case .offered:
            "Version \(model.latest) is available. You have \(model.installed). Updates can bring new models."
        case .updating:
            "Installing version \(model.latest). You can hide this and keep working."
        case .updated(let version):
            "You have version \(version)."
        case .failed(let why): why
        }
    }
}
