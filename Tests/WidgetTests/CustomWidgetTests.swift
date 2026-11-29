import Foundation
import Testing
@testable import Toasty

/// Custom widgets: reading manifests and views, which events reach which
/// widget, and `watch` patterns.
@Suite struct CustomWidgetTests {
    private func manifest(_ json: String) throws -> CustomWidgetManifest {
        try CustomWidgetManifest.parse(Data(json.utf8))
    }

    private func problem(_ json: String) -> String? {
        do { _ = try manifest(json); return nil } catch { return "\(error)" }
    }

    @Test func minimalManifestTakesDefaults() throws {
        let m = try manifest(#"{"name": "Hello", "run": "./hello.sh"}"#)
        #expect(m.mode == .once)
        #expect(m.sizes == WidgetPreset.allCases)
        #expect(m.internet == false)
        #expect(m.every == nil)
    }

    @Test func fullManifest() throws {
        let m = try manifest("""
        {"name": "CI", "run": "./ci.sh", "sizes": ["large", "small"], "mode": "live", "every": "2m",
         "on": ["git.changed", "claude.*"], "watch": ["*.log"], "internet": "Reads runs", "fit": true,
         "options": [{"id": "style", "type": "choice", "choices": ["Ring", "Number"]},
                     {"id": "loud", "type": "toggle", "label": "Loud"}]}
        """)
        // Sizes come back in the grid's order.
        #expect(m.sizes == [.small, .large])
        #expect(m.every == 120)
        #expect(m.internet && m.internetReason == "Reads runs")
        #expect(m.options.map(\.id) == ["style", "loud"])
        #expect(m.options[0].defaultValue == .string("Ring"))
        #expect(m.options[1].defaultValue == .bool(false))
        #expect(m.fit)
    }

    @Test func badManifestsSayWhy() {
        #expect(problem("{") != nil)
        #expect(problem(#"{"run": "x"}"#)?.contains("name") == true)
        #expect(problem(#"{"name": "A"}"#)?.contains("run") == true)
        #expect(problem(#"{"name": "A", "run": "x", "sizes": ["huge"]}"#)?.contains("huge") == true)
        #expect(problem(#"{"name": "A", "run": "x", "on": ["claude.nope"]}"#)?.contains("claude.nope") == true)
        #expect(problem(#"{"name": "A", "run": "x", "every": "0s"}"#) != nil)
        #expect(problem(#"{"name": "A", "run": "x", "colour": "red"}"#)?.contains("colour") == true)
        #expect(problem(#"{"name": "A", "run": "x", "internet": 1}"#) != nil)
    }

    @Test func durations() {
        #expect(CustomWidgetManifest.duration("5s") == 5)
        #expect(CustomWidgetManifest.duration("1m") == 60)
        #expect(CustomWidgetManifest.duration("1h") == 3600)
        #expect(CustomWidgetManifest.duration(30.0) == 30)
        #expect(CustomWidgetManifest.duration("soon") == nil)
    }

    @Test func onceWidgetsHearWhatTheyList() throws {
        let m = try manifest(#"{"name": "A", "run": "x", "on": ["claude.tool*"]}"#)
        #expect(m.listens(to: "widget.shown"))
        #expect(m.listens(to: "action"))
        #expect(m.listens(to: "claude.toolStarted"))
        #expect(!m.listens(to: "claude.turnEnded"))
        #expect(!m.listens(to: "git.changed"))
        let live = try manifest(#"{"name": "A", "run": "x", "mode": "live"}"#)
        #expect(live.listens(to: "git.changed"))
    }

    @Test func everyEventExampleIsValidJSONOfItsType() throws {
        for e in CustomWidgetEvents.catalog {
            for x in e.examples {
                let o = try JSONSerialization.jsonObject(with: Data(x.utf8)) as? [String: Any]
                #expect(o?["type"] as? String == e.type, "\(e.type)")
            }
        }
        #expect(Set(CustomWidgetEvents.catalog.map(\.type)).count == CustomWidgetEvents.catalog.count)
    }

    @Test func outputShortcutAndState() throws {
        let out = try CustomWidgetOutput.parse(Data(#"{"value": {"text": "12", "caption": "PRs"}, "state": {"n": 1}, "badge": 3}"#.utf8))
        #expect(out.view?.type == "value")
        #expect(out.view?.string("caption") == "PRs")
        #expect(out.state == .object(["n": .number(1)]))
        #expect(out.badge == "3")
    }

    @Test func blocksAreNamedByTheirKey() throws {
        let out = try CustomWidgetOutput.parse(Data("""
        {"view": {"vstack": [
          {"button": "Deploy", "symbol": "paperplane", "id": "go"},
          "plain words",
          {"ring": 0.5, "center": "50%"},
          {"scroll": {"text": "inside"}}
        ]}}
        """.utf8))
        let kids = out.view?.children ?? []
        #expect(kids.map(\.type) == ["button", "text", "ring", "scroll"])
        // A bare id is a callback action.
        #expect(kids[0].action?["id"] as? String == "go")
        #expect(kids[2].mainNumber == 0.5)
        #expect(kids[3].children.first?.type == "text")
    }

    @Test func badViewsSayWhere() {
        func problem(_ s: String) -> String? {
            do { _ = try CustomWidgetOutput.parse(Data(s.utf8)); return nil } catch { return "\(error)" }
        }
        #expect(problem("not json")?.contains("JSON") == true)
        #expect(problem(#"{"view": {"vstack": [{"txt": "typo"}]}}"#)?.contains("view.vstack[0]") == true)
        #expect(problem(#"{"view": {"hstack": "not a list"}}"#) != nil)
        #expect(problem(#"{"nothing": true}"#) != nil)
        // State alone is fine (the last view stays).
        #expect(problem(#"{"state": {"a": 1}}"#) == nil)
    }

    @Test func colours() {
        #expect(CWColor.hex("#FF6A3D") != nil)
        #expect(CWColor.hex("#fff") != nil)
        #expect(CWColor.hex("FF6A3D") == nil)
        #expect(CWColor.parse("green") != nil)
        #expect(CWColor.parse(["light": "#222222", "dark": "#EEEEEE"]) != nil)
        #expect(CWColor.parse("nonsense") == nil)
    }

    @Test func watchPatterns() {
        #expect(FolderWatch.matches("package.json", ["package.json"]))
        #expect(FolderWatch.matches("storage/logs/laravel.log", ["*.log"]))
        #expect(FolderWatch.matches("logs/a.log", ["logs/*.log"]))
        #expect(!FolderWatch.matches("src/app.ts", ["*.log", "package.json"]))
    }

    @Test func jsonValueRoundTrips() throws {
        let any: Any = ["a": [1, 2.5, "x", true, NSNull()] as [Any]]
        let v = JSONValue(any: any)
        let back = JSONValue(any: v.any)
        #expect(v == back)
        #expect(v == .object(["a": .array([.number(1), .number(2.5), .string("x"), .bool(true), .null])]))
    }

    @Test func toastyKnowsItsOwnUneditedCopies() {
        let signed = CustomWidgetSetup.signed("# Toasty widgets\n\nSome text.\n")
        #expect(CustomWidgetSetup.isUneditedCopy(Data(signed.utf8)))
        // Edited by a person: left alone.
        let edited = signed.replacingOccurrences(of: "Some text.", with: "My own text.")
        #expect(!CustomWidgetSetup.isUneditedCopy(Data(edited.utf8)))
        // Someone else's file of the same name.
        #expect(!CustomWidgetSetup.isUneditedCopy(Data("# My skill\n".utf8)))
        // The skill's instructions use the tool's full path.
        #expect(CustomWidgetSetup.instructions.contains("~/.local/bin/\(CustomWidgetSetup.toolName) check"))
    }

    @Test func customItemsKeepTheirWidgetAndOptions() throws {
        var item = WidgetItem(kind: .custom, span: 2, units: 2)
        item.custom = "ci"
        item.customOptions = ["repo": .string("me/x")]
        let back = try JSONDecoder().decode(WidgetItem.self, from: JSONEncoder().encode(item))
        #expect(back.custom == "ci")
        #expect(back.customOptions == ["repo": .string("me/x")])
        #expect(WidgetSpace(name: "S", widgets: [item]).current.widgets.count == 1)
    }
}
