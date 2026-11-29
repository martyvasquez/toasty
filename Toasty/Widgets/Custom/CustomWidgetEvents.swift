import AppKit
import Foundation

// MARK: - Events
//
// What a custom widget hears. The catalog is the one list of them: the
// runner checks names against it, and `toasty-widget events` prints it (with
// the examples the guide shows). Claude's events come from `ClaudeEventTap`,
// which reads the same messages from Claude Code as the conversation does.

nonisolated enum CustomWidgetEvents {
    struct Entry {
        let type: String
        let group: String
        let when: String
        /// Each a JSON object, as a script receives it in `event`.
        let examples: [String]
    }

    /// Sent to every widget, whether or not its `on` names them.
    static let alwaysSent: Set<String> = ["widget.shown", "timer", "action", "option.changed"]

    static var types: Set<String> { Set(catalog.map(\.type)) }

    static let catalog: [Entry] = [
        // Widget
        Entry(type: "widget.shown", group: "Widget",
              when: "It comes on screen: added, app launched, its space or workspace shown, a live script restarted. reason: added, launched, spaceShown, workspaceShown, restarted, reloaded",
              examples: [#"{"type": "widget.shown", "reason": "launched"}"#]),
        Entry(type: "widget.hidden", group: "Widget",
              when: "It leaves the screen. A live script is stopped 2 s later",
              examples: [#"{"type": "widget.hidden", "reason": "spaceHidden"}"#]),
        Entry(type: "widget.resized", group: "Widget", when: "Someone picks another size",
              examples: [#"{"type": "widget.resized", "size": "large", "width": 356, "height": 356}"#]),
        Entry(type: "timer", group: "Widget", when: "Each `every` tick",
              examples: [#"{"type": "timer", "tick": 42}"#]),
        Entry(type: "action", group: "Widget", when: "Someone clicks, toggles or types in your view",
              examples: [#"{"type": "action", "id": "start", "value": null}"#, #"{"type": "action", "id": "sound", "value": true}"#]),
        Entry(type: "option.changed", group: "Widget", when: "An option is changed in edit mode",
              examples: [#"{"type": "option.changed", "id": "style", "value": "Number"}"#]),
        Entry(type: "appearance.changed", group: "Widget", when: "Light or dark mode switches",
              examples: [#"{"type": "appearance.changed", "appearance": "light"}"#]),
        // Workspace
        Entry(type: "workspace.changed", group: "Workspace", when: "The window switches to another workspace",
              examples: [#"{"type": "workspace.changed", "name": "Toasty", "path": "/Users/you/Development/Toasty", "branch": "main"}"#]),
        Entry(type: "git.changed", group: "Workspace", when: "Branch, staged or unstaged files, or commits change",
              examples: [#"{"type": "git.changed", "branch": "main", "changed": 3, "staged": 1, "ahead": 2, "behind": 0, "lastCommit": {"hash": "19dd1b1", "subject": "Find in a conversation", "date": "2026-11-28T21:04:00Z"}}"#]),
        Entry(type: "files.changed", group: "Workspace", when: "A file matching `watch` changes",
              examples: [#"{"type": "files.changed", "paths": ["storage/logs/laravel.log"]}"#]),
        // Claude: the conversation
        Entry(type: "claude.sessionStarted", group: "Claude: the conversation", when: "A conversation starts or is resumed",
              examples: [#"{"type": "claude.sessionStarted", "sessionId": "6b1f0c2e-…", "resumed": false, "model": "claude-opus-5-5", "mode": "default"}"#]),
        Entry(type: "claude.titleChanged", group: "Claude: the conversation", when: "The conversation gets its title, or is renamed",
              examples: [#"{"type": "claude.titleChanged", "title": "Custom widget building"}"#]),
        Entry(type: "claude.modelChanged", group: "Claude: the conversation", when: "The model is switched",
              examples: [#"{"type": "claude.modelChanged", "model": "claude-sonnet-5-5"}"#]),
        Entry(type: "claude.modeChanged", group: "Claude: the conversation",
              when: "The permission mode changes (default, acceptEdits, plan, auto, bypassPermissions)",
              examples: [#"{"type": "claude.modeChanged", "mode": "plan"}"#]),
        Entry(type: "claude.usage", group: "Claude: the conversation", when: "Context or plan usage changes",
              examples: [#"{"type": "claude.usage", "contextPercent": 41, "sessionPercent": 23, "weekPercent": 61}"#]),
        Entry(type: "claude.limit", group: "Claude: the conversation", when: "A plan limit warns, is hit, or resets. status: warning, reached or reset",
              examples: [#"{"type": "claude.limit", "limit": "session", "status": "warning", "percent": 90, "resetsAt": "2026-11-29T03:00:00Z"}"#]),
        Entry(type: "claude.compacting", group: "Claude: the conversation", when: "Claude Code starts compacting the conversation",
              examples: [#"{"type": "claude.compacting"}"#]),
        Entry(type: "claude.compacted", group: "Claude: the conversation", when: "Compaction finishes",
              examples: [#"{"type": "claude.compacted", "trigger": "auto", "tokensBefore": 184000}"#]),
        Entry(type: "claude.retrying", group: "Claude: the conversation", when: "Claude Code retries a failed API call",
              examples: [#"{"type": "claude.retrying", "attempt": 2, "reason": "overloaded"}"#]),
        Entry(type: "claude.error", group: "Claude: the conversation", when: "A turn fails with an error",
              examples: [#"{"type": "claude.error", "message": "API Error: 529 Overloaded"}"#]),
        // Claude: turns
        Entry(type: "claude.turnStarted", group: "Claude: turns", when: "You send a message and Claude starts working",
              examples: [#"{"type": "claude.turnStarted", "prompt": "Add a CI widget to the guide", "attachments": 1}"#]),
        Entry(type: "claude.text", group: "Claude: turns", when: "Claude finishes a block of reply text, as the reply streams",
              examples: [#"{"type": "claude.text", "text": "I'll start by reading the workflow file."}"#]),
        Entry(type: "claude.waiting", group: "Claude: turns", when: "Claude needs you: a permission or a question",
              examples: [#"{"type": "claude.waiting", "reason": "permission", "tool": "Bash", "summary": "npm publish"}"#,
                         #"{"type": "claude.waiting", "reason": "question", "question": "Which branch should I deploy?", "choices": ["staging", "main"]}"#]),
        Entry(type: "claude.answered", group: "Claude: turns", when: "You answered: allowed, denied, or chose an option",
              examples: [#"{"type": "claude.answered", "reason": "permission", "decision": "allowed"}"#,
                         #"{"type": "claude.answered", "reason": "question", "decision": "staging"}"#]),
        Entry(type: "claude.turnEnded", group: "Claude: turns", when: "Claude finishes, is stopped, or fails. outcome: done, stopped (you pressed Esc) or error",
              examples: [#"{"type": "claude.turnEnded", "outcome": "done", "durationSeconds": 84, "tools": 12, "reply": "Done. The CI widget now…", "tokens": {"input": 18234, "output": 2210}}"#]),
        // Claude: tools and agents
        Entry(type: "claude.toolStarted", group: "Claude: tools and agents", when: "Claude, or one of its subagents, starts a tool. agent: the subagent's id, or null for Claude itself",
              examples: [#"{"type": "claude.toolStarted", "id": "toolu_01", "tool": "Bash", "summary": "npm test", "input": {"command": "npm test"}, "agent": null}"#,
                         #"{"type": "claude.toolStarted", "id": "toolu_03", "tool": "Grep", "summary": "WidgetKind", "input": {"pattern": "WidgetKind"}, "agent": "toolu_02"}"#]),
        Entry(type: "claude.toolFinished", group: "Claude: tools and agents", when: "That tool finishes or fails. output: the first 10,000 characters",
              examples: [#"{"type": "claude.toolFinished", "id": "toolu_01", "tool": "Bash", "summary": "npm test", "seconds": 12.4, "failed": true, "output": "3 failing\n  1) Cart totals…", "agent": null}"#]),
        Entry(type: "claude.subagentStarted", group: "Claude: tools and agents", when: "Claude starts a subagent",
              examples: [#"{"type": "claude.subagentStarted", "id": "toolu_02", "agentType": "Explore", "description": "Find the widget code"}"#]),
        Entry(type: "claude.subagentFinished", group: "Claude: tools and agents", when: "The subagent finishes",
              examples: [#"{"type": "claude.subagentFinished", "id": "toolu_02", "seconds": 48, "tools": 17, "failed": false}"#]),
        Entry(type: "claude.backgroundChanged", group: "Claude: tools and agents", when: "A background task (a dev server, a long command, a monitor) starts or stops",
              examples: [#"{"type": "claude.backgroundChanged", "tasks": [{"id": "b1", "type": "bash", "description": "npm run dev", "runningSeconds": 310}]}"#]),
    ]

    /// An example event of this type, as a script would receive it.
    static func example(_ type: String) -> [String: Any]? {
        guard let json = catalog.first(where: { $0.type == type })?.examples.first,
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

// MARK: - Claude's events, from a conversation's messages

/// Reads one conversation's messages from Claude Code (and what the user
/// does in it) and posts the events custom widgets hear. Costs nothing
/// when no custom widget is on screen.
@MainActor
final class ClaudeEventTap {
    private weak var conversation: ClaudeConversation?
    /// Tools under way: their name, summary, start, and who ran them.
    private var tools: [String: (tool: String, summary: String, started: Date, agent: String?, children: Int)] = [:]
    private var toolsThisTurn = 0
    private var lastSession: String?
    private var lastTitle: String?
    private var lastBackground: Set<String> = []

    init(_ conversation: ClaudeConversation) {
        self.conversation = conversation
    }

    private var listening: Bool { CustomWidgetHost.shared.anyRunning }

    private func post(_ event: [String: Any]) {
        guard let c = conversation else { return }
        var e = event
        e["tab"] = ["id": c.id.uuidString, "title": c.title]
        CustomWidgetHost.shared.post(e, workspace: c.workspace?.id)
    }

    // MARK: From Claude Code

    /// One SDK message, as `handleSDK` gets it live.
    func sdk(_ m: [String: Any], interrupted: Bool) {
        guard listening, let c = conversation else { return }
        let parent = m["parent_tool_use_id"] as? String
        switch m["type"] as? String {
        case "system":
            switch m["subtype"] as? String {
            case "init":
                guard let id = m["session_id"] as? String, id != lastSession else { return }
                let resumed = lastSession == nil && c.sessionID == id
                lastSession = id
                post(["type": "claude.sessionStarted", "sessionId": id, "resumed": resumed,
                      "model": m["model"] as? String ?? NSNull(), "mode": m["permissionMode"] as? String ?? "default"])
            case "compact_boundary":
                let meta = m["compact_metadata"] as? [String: Any] ?? [:]
                post(["type": "claude.compacted", "trigger": meta["trigger"] as? String ?? "auto",
                      "tokensBefore": meta["pre_tokens"] as? Int ?? NSNull()])
            case "status":
                if m["status"] as? String == "compacting" { post(["type": "claude.compacting"]) }
            case "api_retry":
                post(["type": "claude.retrying", "attempt": m["attempt"] as? Int ?? 1,
                      "reason": (m["error"] as? String) ?? (m["error_status"] as? Int).map { "HTTP \($0)" } ?? "unknown"])
            case "session_title_changed":
                guard let t = m["title"] as? String, !t.isEmpty, t != lastTitle else { return }
                lastTitle = t
                post(["type": "claude.titleChanged", "title": t])
            case "background_tasks_changed":
                let tasks = (m["tasks"] as? [[String: Any]] ?? []).filter { $0["ambient"] as? Bool != true }
                let ids = Set(tasks.compactMap { $0["task_id"] as? String })
                guard ids != lastBackground else { return }
                lastBackground = ids
                let running = Dictionary(c.backgroundTasks.map { ($0.id, $0.started) }, uniquingKeysWith: { a, _ in a })
                post(["type": "claude.backgroundChanged", "tasks": tasks.map { t -> [String: Any] in
                    let id = t["task_id"] as? String ?? ""
                    return ["id": id, "type": t["task_type"] as? String ?? "", "description": t["description"] as? String ?? "",
                            "runningSeconds": Int(Date().timeIntervalSince(running[id] ?? Date()))]
                }])
            default: break
            }

        case "assistant":
            guard let message = m["message"] as? [String: Any], message["model"] as? String != "<synthetic>" else { return }
            for block in message["content"] as? [[String: Any]] ?? [] {
                switch block["type"] as? String {
                case "text" where parent == nil:
                    let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { post(["type": "claude.text", "text": text]) }
                case "tool_use":
                    guard let id = block["id"] as? String, tools[id] == nil else { continue }
                    let name = block["name"] as? String ?? "Tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    let summary = ClaudeToolInfo.summary(name, input, cwd: c.cwd)
                    tools[id] = (name, summary, Date(), parent, 0)
                    toolsThisTurn += 1
                    if let parent, var p = tools[parent] { p.children += 1; tools[parent] = p }
                    post(["type": "claude.toolStarted", "id": id, "tool": name, "summary": summary,
                          "input": input, "agent": parent ?? NSNull()])
                    if name == "Task" || name == "Agent" {
                        post(["type": "claude.subagentStarted", "id": id,
                              "agentType": input["subagent_type"] as? String ?? "general-purpose",
                              "description": input["description"] as? String ?? summary])
                    }
                default: break
                }
            }

        case "user":
            guard let message = m["message"] as? [String: Any] else { return }
            for block in message["content"] as? [[String: Any]] ?? [] where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String, let t = tools.removeValue(forKey: id) else { continue }
                let failed = block["is_error"] as? Bool ?? false
                let seconds = (Date().timeIntervalSince(t.started) * 10).rounded() / 10
                post(["type": "claude.toolFinished", "id": id, "tool": t.tool, "summary": t.summary, "seconds": seconds,
                      "failed": failed, "output": String(ClaudeConversation.resultText(block["content"]).prefix(10_000)),
                      "agent": t.agent ?? NSNull()])
                if t.tool == "Task" || t.tool == "Agent" {
                    post(["type": "claude.subagentFinished", "id": id, "seconds": Int(seconds.rounded()),
                          "tools": t.children, "failed": failed])
                }
            }

        case "rate_limit_event":
            guard let info = m["rate_limit_info"] as? [String: Any] else { return }
            let type = info["rateLimitType"] as? String ?? "five_hour"
            let status: String = switch info["status"] as? String {
            case "rejected": "reached"
            case "allowed_warning": "warning"
            default: "reset"
            }
            post(["type": "claude.limit",
                  "limit": type == "five_hour" ? "session" : type == "seven_day" ? "week" : type,
                  "status": status,
                  "percent": (info["utilization"] as? Double).map { Int(($0 * 100).rounded()) } ?? NSNull(),
                  "resetsAt": (info["resetsAt"] as? Double).map { CustomWidgetEvents.iso(Date(timeIntervalSince1970: $0)) } ?? NSNull()])

        case "result":
            let subtype = m["subtype"] as? String ?? ""
            let isError = m["is_error"] as? Bool ?? false
            let outcome = interrupted ? "stopped" : subtype == "success" && !isError ? "done" : "error"
            let usage = m["usage"] as? [String: Any] ?? [:]
            let input = (usage["input_tokens"] as? Int ?? 0) + (usage["cache_read_input_tokens"] as? Int ?? 0)
                + (usage["cache_creation_input_tokens"] as? Int ?? 0)
            let reply = m["result"] as? String ?? ""
            if outcome == "error" {
                let errors = (m["errors"] as? [String])?.joined(separator: "\n")
                post(["type": "claude.error", "message": reply.isEmpty ? (errors ?? subtype) : reply])
            }
            post(["type": "claude.turnEnded", "outcome": outcome,
                  "durationSeconds": Int(((m["duration_ms"] as? Double) ?? 0) / 1000),
                  "tools": toolsThisTurn, "reply": reply,
                  "tokens": ["input": input, "output": usage["output_tokens"] as? Int ?? 0]])
            toolsThisTurn = 0
            tools.removeAll()

        default: break
        }
    }

    // MARK: From Toasty

    func turnStarted(prompt: String, attachments: Int) {
        guard listening else { return }
        toolsThisTurn = 0
        post(["type": "claude.turnStarted", "prompt": prompt, "attachments": attachments])
    }

    func waiting(_ r: ClaudePermissionRequest) {
        guard listening else { return }
        if r.toolName == "AskUserQuestion", let q = (r.input["questions"] as? [[String: Any]])?.first {
            post(["type": "claude.waiting", "reason": "question", "question": q["question"] as? String ?? "",
                  "choices": (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }])
        } else {
            post(["type": "claude.waiting", "reason": "permission", "tool": r.toolName,
                  "summary": ClaudeToolInfo.summary(r.toolName, r.input, cwd: conversation?.cwd ?? "")])
        }
    }

    func answered(_ r: ClaudePermissionRequest, _ response: [String: Any]) {
        guard listening else { return }
        if r.toolName == "AskUserQuestion" {
            let answers = (response["updatedInput"] as? [String: Any])?["answers"] as? [String: Any]
            let first = answers?.values.first.map { "\($0)" }
            post(["type": "claude.answered", "reason": "question",
                  "decision": response["behavior"] as? String == "deny" ? "denied" : first ?? "answered"])
        } else {
            post(["type": "claude.answered", "reason": "permission",
                  "decision": response["behavior"] as? String == "deny" ? "denied" : "allowed"])
        }
    }

    func modeChanged(_ mode: String) {
        guard listening else { return }
        post(["type": "claude.modeChanged", "mode": mode])
    }

    func modelChanged(_ model: String) {
        guard listening else { return }
        post(["type": "claude.modelChanged", "model": model])
    }

    func usageChanged() {
        guard listening, let c = conversation else { return }
        post(["type": "claude.usage"].merging(Self.usage(c)) { a, _ in a })
    }

    /// Context and plan usage, in percent (null until measured).
    static func usage(_ c: ClaudeConversation) -> [String: Any] {
        func limit(_ type: String) -> Any {
            c.rateLimits.first { $0.type == type }?.utilization.map { Int(($0 * 100).rounded()) } ?? NSNull()
        }
        let context: Any = c.context.map { u in
            u.maxTokens > 0 ? Int((Double(u.totalTokens) / Double(u.maxTokens) * 100).rounded()) : Int(u.percentage.rounded())
        } ?? NSNull()
        return ["contextPercent": context, "sessionPercent": limit("five_hour"), "weekPercent": limit("seven_day")]
    }
}
