import Foundation
import Testing
@testable import Toasty

@Suite struct ClaudeSetupTests {
    @Test func readsSignedIn() {
        let json = #"{"loggedIn": true, "authMethod": "claude.ai", "email": "a@example.com"}"#
        #expect(ClaudeSetup.parseSignIn(json) == .signedIn(email: "a@example.com"))
        #expect(ClaudeSetup.parseSignIn(#"{"loggedIn": true, "authMethod": "api_key"}"#) == .signedIn(email: nil))
    }

    @Test func readsSignedOut() {
        #expect(ClaudeSetup.parseSignIn(#"{"loggedIn": false}"#) == .signedOut)
    }

    /// An older `claude` without `auth status`, or noise: not held against setup.
    @Test func unreadableIsUnknown() {
        #expect(ClaudeSetup.parseSignIn("") == .unknown)
        #expect(ClaudeSetup.parseSignIn("error: unknown command 'auth'") == .unknown)
        #expect(ClaudeSetup.parseSignIn(#"{"email": "a@example.com"}"#) == .unknown)
    }

    @Test func skipsOutputBeforeTheJSON() {
        #expect(ClaudeSetup.parseSignIn("Welcome!\n{\"loggedIn\": false}") == .signedOut)
    }

    @Test func minimumClaude() {
        #expect(ClaudeSetup.isOlder("2.1.200", than: ClaudeSetup.minimumClaude))
        #expect(!ClaudeSetup.isOlder("2.1.319", than: ClaudeSetup.minimumClaude))
        #expect(!ClaudeSetup.isOlder("2.1.1000", than: ClaudeSetup.minimumClaude))
        #expect(!ClaudeSetup.isOlder("2.2.0", than: ClaudeSetup.minimumClaude))
    }

    @Test func scriptStopsAtFirstFailure() {
        #expect(ClaudeSetup.script([]) == nil)
        let s = ClaudeSetup.script([("Updating Claude Code", "claude update"), ("Signing in to Claude", "claude auth login")])!
        #expect(s.hasPrefix(#"export PATH="$HOME/.local/bin:$PATH" && "#))
        #expect(s.contains("&& claude update && echo && "))
        #expect(s.hasSuffix("&& claude auth login && echo"))
    }

    @Test func homebrewPackage() {
        #expect(ClaudeSetup.homebrewPackage("/opt/homebrew/Caskroom/claude-code/2.1.301/claude", resolve: false) == "claude-code")
        #expect(ClaudeSetup.homebrewPackage("/usr/local/Cellar/node/22.1.0/bin/node", resolve: false) == "node")
        #expect(ClaudeSetup.homebrewPackage("/Users/a/.local/bin/claude", resolve: false) == nil)
    }

    @Test func shellQuoted() {
        #expect(ClaudeSetup.shellQuoted("/Users/a b/bin/claude") == "'/Users/a b/bin/claude'")
        #expect(ClaudeSetup.shellQuoted("it's") == #"'it'\''s'"#)
    }
}

@Suite struct TranscriptLinesTests {
    /// Same result as `Data.split(separator: 0x0A)`, which it replaces.
    @Test(arguments: ["", "\n", "a", "a\n", "a\nbb\n\n\nccc", "\n\na\n", "{\"x\":1}\n{\"y\":2}\n"])
    func matchesSplit(text: String) {
        let data = Data(text.utf8)
        #expect(ClaudeConversation.lines(data).map { Data($0) } == data.split(separator: 0x0A).map { Data($0) })
        // A slice doesn't start at index 0.
        let slice = (Data("xx".utf8) + data).dropFirst(2)
        #expect(ClaudeConversation.lines(slice).map { Data($0) } == data.split(separator: 0x0A).map { Data($0) })
    }

    // MARK: Updates

    private func source(_ path: String, package: String? = nil, channel: String? = nil,
                        environment: [String: String] = [:]) -> ClaudeUpdate.Source? {
        ClaudeUpdate.source(path: path, homebrewPackage: package, brew: "/opt/homebrew/bin/brew",
                            channel: channel, environment: environment)
    }

    @Test func updatesFromTheUsersChannel() {
        let latest = source("/Users/a/.local/bin/claude")
        #expect(latest?.latest.lastPathComponent == "latest")
        #expect(latest?.command == "'/Users/a/.local/bin/claude' update")
        #expect(source("/Users/a/.local/bin/claude", channel: "stable")?.latest.lastPathComponent == "stable")
    }

    @Test func homebrewUpdatesThroughHomebrew() {
        let s = source("/opt/homebrew/bin/claude", package: "claude-code@latest")
        #expect(s?.latest.absoluteString == "https://formulae.brew.sh/api/cask/claude-code@latest.json")
        #expect(s?.command.hasSuffix("upgrade --cask claude-code@latest") == true)
        #expect(source("/opt/homebrew/bin/claude", package: "node") == nil)
    }

    @Test func leavesManagedCopiesAlone() {
        #expect(source("/nix/store/x/bin/claude") == nil)
        #expect(source("/Users/a/.local/bin/claude", environment: ["DISABLE_UPDATES": "1"]) == nil)
        #expect(source("/Users/a/.local/bin/claude", environment: ["DISABLE_UPDATES": "0"]) != nil)
    }

    @Test func readsTheNewestVersion() {
        #expect(ClaudeUpdate.version(in: Data("2.1.355\n".utf8)) == "2.1.355")
        #expect(ClaudeUpdate.version(in: Data(#"{"token":"claude-code","version":"2.1.352"}"#.utf8)) == "2.1.352")
        #expect(ClaudeUpdate.version(in: Data("<html>Not found</html>".utf8)) == nil)
    }

    @Test func updateOutputWithoutColors() {
        #expect(ClaudeUpdate.lastLines("one\n\u{1B}[31mtwo\u{1B}[0m\n\nthree\n", 2) == "two\nthree")
    }
}
