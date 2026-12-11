import Foundation

/// Toasty's shell integration: small scripts (in Resources/ShellIntegration)
/// that have zsh and fish mark where prompts and commands begin and end
/// (OSC 133), so Toasty knows when a shell is ready for what it types. The
/// user's own startup files load exactly as before: the scripts hand
/// straight back to them (the way Ghostty and kitty do it).
///
/// - zsh: ZDOTDIR points at Toasty's folder, whose .zshenv puts ZDOTDIR
///   back (the original is in TOASTY_ZSH_ZDOTDIR), reads the user's
///   .zshenv and adds the hooks.
/// - fish: Toasty's folder goes first in XDG_DATA_DIRS, so fish loads its
///   vendor_conf.d script, which takes the folder back out.
/// - Other shells (bash, …) are left alone.
///
/// On unless turned off in Settings ▸ Terminal.
enum ShellIntegration {
    static let enabledKey = "ToastyShellIntegration"

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    private static var folder: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("ShellIntegration", isDirectory: true)
    }

    /// Adds the integration for `shell` to a new shell's environment; true
    /// if it did (the shell will send OSC 133 marks).
    @discardableResult
    static func apply(to env: inout [String: String], shell: String) -> Bool {
        guard isEnabled, let folder else { return false }
        switch (shell as NSString).lastPathComponent {
        case "zsh":
            let dir = folder.appendingPathComponent("zsh").path
            guard FileManager.default.isReadableFile(atPath: dir + "/.zshenv") else { return false }
            if let original = env["ZDOTDIR"] { env["TOASTY_ZSH_ZDOTDIR"] = original }
            env["ZDOTDIR"] = dir
        case "fish":
            let dir = folder.appendingPathComponent("fish").path
            guard FileManager.default.fileExists(atPath: dir + "/vendor_conf.d") else { return false }
            // fish's own default when XDG_DATA_DIRS isn't set.
            let existing = env["XDG_DATA_DIRS"].flatMap { $0.isEmpty ? nil : $0 }
            if existing == nil { env["TOASTY_FISH_XDG_UNSET"] = "1" }
            env["XDG_DATA_DIRS"] = dir + ":" + (existing ?? "/usr/local/share:/usr/share")
            env["TOASTY_FISH_XDG_DIR"] = dir
            return true
        default:
            return false
        }
        return true
    }
}
