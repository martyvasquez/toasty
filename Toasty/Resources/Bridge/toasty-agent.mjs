// Toasty: bridge between a Claude conversation tab and the Claude Agent SDK.
//
// Deliberately minimal: it starts one SDK query configured to behave like
// the interactive CLI (Claude Code system prompt + tools presets, user /
// project / local settings, the installed `claude` executable) and relays
// JSON lines over stdio. It makes no decisions of its own.
//
// stdin  (from Toasty): start | user | interrupt | permission_response | set_permission_mode | set_model | set_mcp_servers
//                       | remote_control | context_usage | mcp_result
// stdout (to Toasty):   ready | sdk | models | commands | permission_request | permission_cancel | error | end
//                       | remote_control_init | remote_control | context_usage | mcp_call
//
// `node toasty-agent.mjs fork '<json>'` instead forks a saved session with
// the SDK's forkSession ({sessionId, upToMessageId, title, dir}), prints
// {"sessionId": …} or {"error": …} and exits. No query is started.
//
// `node toasty-agent.mjs selftest` loads the SDK, checks the functions this
// bridge calls exist, prints {"ok": …} and exits. No query, no tokens.
//
// The SDK is the bundled copy unless TOASTY_SDK_PATH names another sdk.mjs
// (one Toasty downloaded to match the installed `claude`; see ClaudeSDK.swift).
import { pathToFileURL } from "node:url";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const out = (msg) => process.stdout.write(JSON.stringify(msg) + "\n");

const sdkPath = process.env.TOASTY_SDK_PATH;
delete process.env.TOASTY_SDK_PATH; // Toasty's own; not for Claude Code.
// Claude in Chrome (the Chrome extension driving the user's real Chrome).
// The interactive CLI turns it on from the user's "Enabled by default"
// choice in /chrome; a session started through the SDK doesn't read that,
// so Toasty passes --chrome itself unless the user turned the default off.
function chromeEnabled() {
  try {
    const dir = process.env.CLAUDE_CONFIG_DIR;
    const file = dir ? join(dir, ".claude.json") : join(homedir(), ".claude.json");
    return JSON.parse(readFileSync(file, "utf8")).claudeInChromeDefaultEnabled !== false;
  } catch {
    return true;
  }
}

const { query, forkSession } = await import(sdkPath ? pathToFileURL(sdkPath).href : "./claude-agent-sdk.mjs");

if (process.argv[2] === "selftest") {
  const ok = typeof query === "function" && typeof forkSession === "function";
  out({ ok });
  process.exit(ok ? 0 : 1);
}

if (process.argv[2] === "fork") {
  try {
    const a = JSON.parse(process.argv[3] ?? "{}");
    const r = await forkSession(a.sessionId, { dir: a.dir, upToMessageId: a.upToMessageId, title: a.title });
    out({ sessionId: r.sessionId });
  } catch (e) {
    out({ error: String(e?.message ?? e) });
  }
  process.exit(0);
}

// `node toasty-agent.mjs ask '<json>'`: one question to a small model, as a
// query of its own ({prompt, system, dir, pathToClaudeCodeExecutable}):
// no tools, one turn, nothing saved to disk, so it leaves no session
// behind and never touches the conversation it's asked about. Prints
// {"result": …} or {"error": …} and exits.
if (process.argv[2] === "ask") {
  try {
    const a = JSON.parse(process.argv[3] ?? "{}");
    const options = {
      cwd: a.dir,
      model: "haiku",
      systemPrompt: a.system,
      tools: [],
      maxTurns: 1,
      persistSession: false,
      // The user's own settings only (how they sign in, which provider):
      // not the project's instructions, hooks or servers.
      settingSources: ["user"],
      env: { ...process.env, CLAUDE_AGENT_SDK_CLIENT_APP: "toasty" },
    };
    if (a.pathToClaudeCodeExecutable) options.pathToClaudeCodeExecutable = a.pathToClaudeCodeExecutable;
    let reply = null;
    for await (const m of query({ prompt: a.prompt, options })) {
      if (m.type !== "result") continue;
      reply = m.subtype === "success" && !m.is_error
        ? { result: String(m.result ?? "") }
        : { error: String(m.result ?? m.subtype ?? "failed") };
    }
    out(reply ?? { error: "No answer." });
  } catch (e) {
    out({ error: String(e?.message ?? e) });
  }
  process.exit(0);
}

// Streaming input: user messages are queued here and pulled by the SDK.
const inbox = [];
let wake = null;
let closed = false;
async function* prompts() {
  while (true) {
    while (inbox.length) yield inbox.shift();
    if (closed) return;
    await new Promise((r) => (wake = r));
    wake = null;
  }
}
const push = (m) => { inbox.push(m); wake?.(); };

const pending = new Map(); // permission request id -> resolve
let nextId = 1;
let q = null;

async function canUseTool(toolName, input, opts) {
  const id = String(nextId++);
  return new Promise((resolve) => {
    pending.set(id, resolve);
    opts.signal?.addEventListener("abort", () => {
      if (pending.delete(id)) {
        out({ type: "permission_cancel", id });
        resolve({ behavior: "deny", message: "Cancelled", interrupt: true });
      }
    });
    out({
      type: "permission_request", id, toolName, input,
      toolUseID: opts.toolUseID, suggestions: opts.suggestions ?? [],
      decisionReason: opts.decisionReason, blockedPath: opts.blockedPath,
      title: opts.title, description: opts.description, agentID: opts.agentID,
    });
  });
}

// MCP servers Toasty serves itself (the preview browser, only while the
// user has it turned on in Settings; `start` then lists it in `mcpServers`).
// The tools and what they do are Toasty's: this only relays. Each is an
// in-process server for the SDK, speaking the three MCP requests Claude
// Code makes; a tool call goes to Toasty as `mcp_call` and its answer comes
// back as `mcp_result`.
const mcpCalls = new Map(); // call id -> reply
function relayServer(def) {
  const connect = async (transport) => {
    transport.onmessage = (m) => {
      if (m?.id === undefined || m.id === null) return; // a notification
      const reply = (result) => transport.send({ jsonrpc: "2.0", id: m.id, result }).catch(() => {});
      switch (m.method) {
        case "initialize":
          reply({
            protocolVersion: m.params?.protocolVersion ?? "2025-06-18",
            capabilities: { tools: {} },
            serverInfo: { name: def.name, version: "1" },
            ...(def.instructions ? { instructions: def.instructions } : {}),
          });
          break;
        case "tools/list":
          reply({ tools: def.tools ?? [] });
          break;
        case "tools/call": {
          const id = String(nextId++);
          mcpCalls.set(id, reply);
          out({ type: "mcp_call", id, server: def.name, tool: m.params?.name, input: m.params?.arguments ?? {} });
          break;
        }
        case "ping":
          reply({});
          break;
        default:
          transport.send({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: "Method not found" } }).catch(() => {});
      }
    };
    await transport.start?.();
  };
  return { type: "sdk", name: def.name, instance: { connect } };
}

async function start(msg) {
  const options = {
    cwd: msg.cwd,
    // Behave exactly like the interactive CLI.
    systemPrompt: { type: "preset", preset: "claude_code" },
    tools: { type: "preset", preset: "claude_code" },
    settingSources: ["user", "project", "local"],
    includePartialMessages: true,
    // Like the CLI: a predicted next prompt after each turn (Claude Code
    // honors the user's promptSuggestionEnabled setting).
    promptSuggestions: true,
    canUseTool,
    // Bypass Permissions can be chosen in the mode menu, as the CLI allows
    // with --allow-dangerously-skip-permissions: sessions still start in the
    // user's own default mode; this only lets them switch to it.
    allowDangerouslySkipPermissions: true,
    // Claude Code leaves its Artifact tools out of SDK sessions unless asked
    // (the interactive CLI has them), and without them a claude.ai artifact
    // link can't be read. The user's own environment still decides.
    env: { CLAUDE_CODE_ARTIFACT: "1", ...process.env, CLAUDE_AGENT_SDK_CLIENT_APP: "toasty" },
    stderr: (data) => process.stderr.write(data),
    // Echo user messages on the stream, like `--replay-user-messages`: how
    // messages that didn't come from Toasty's composer (another session's
    // cross-session message, a prompt sent through Remote Control) show up
    // in the transcript where they happened. Output only; nothing changes
    // in what Claude Code does.
    extraArgs: { "replay-user-messages": null, ...(chromeEnabled() ? { chrome: null } : {}) },
  };
  if (msg.pathToClaudeCodeExecutable) options.pathToClaudeCodeExecutable = msg.pathToClaudeCodeExecutable;
  if (msg.resume) options.resume = msg.resume;
  if (Array.isArray(msg.additionalDirectories) && msg.additionalDirectories.length) {
    options.additionalDirectories = msg.additionalDirectories;
  }
  if (Array.isArray(msg.plugins) && msg.plugins.length) options.plugins = msg.plugins;
  for (const def of msg.mcpServers ?? []) (options.mcpServers ??= {})[def.name] = relayServer(def);

  q = query({ prompt: prompts(), options });
  out({ type: "ready" });
  // Claude Code's own model list (what /model offers), for the picker.
  // Always answered (empty if it failed): Toasty holds a conversation that
  // starts on another model than Claude Code's default until it arrives.
  q.supportedModels().then((models) => out({ type: "models", models }), () => out({ type: "models", models: [] }));
  // Claude Code's slash commands in this session (what typing / offers).
  q.supportedCommands().then((commands) => out({ type: "commands", commands }), () => {});
  // Whether Claude Code says Remote Control should start with the session
  // (the user's remoteControlAtStartup setting, as the CLI resolves it), so
  // Toasty can do what the interactive CLI does.
  q.initializationResult().then((init) => out({
    type: "remote_control_init",
    autoEnable: init?.remote_control_auto_enable === true,
    available: init?.remote_control_available !== false,
  }), () => {});
  try {
    for await (const m of q) out({ type: "sdk", message: m });
  } catch (e) {
    out({ type: "error", message: String(e?.message ?? e), fatal: true });
  }
  out({ type: "end" });
  process.exit(0);
}

// The reasoning effort in effect, and the model it's for. `base`: asked
// before any level was chosen, so it's the model's default.
async function reportEffort(base = false) {
  try {
    const applied = (await q?.getSettings?.())?.applied;
    if (applied) out({ type: "effort", effort: applied.effort ?? null, model: applied.model, base });
  } catch {} // An older Claude Code that can't say: Toasty keeps what it has.
}

async function handle(line) {
  let msg;
  try {
    msg = JSON.parse(line);
  } catch {
    // Never silently: a dropped prompt looks like Claude working forever.
    out({ type: "error", message: "Toasty's bridge couldn't read a message from Toasty, so it wasn't sent to Claude Code." });
    return;
  }
  try {
    switch (msg.type) {
      case "start":
        start(msg);
        break;
      case "user": {
        const content = [];
        for (const img of msg.images ?? []) {
          content.push({ type: "image", source: { type: "base64", media_type: img.media_type, data: img.data } });
        }
        if (msg.text) content.push({ type: "text", text: msg.text });
        push({
          type: "user",
          // Toasty's id for the prompt, so it can recognize the echo.
          ...(msg.uuid ? { uuid: msg.uuid } : {}),
          message: { role: "user", content: content.length === 1 && content[0].type === "text" ? msg.text : content },
          parent_tool_use_id: null,
        });
        break;
      }
      case "stop_task":
        await q?.stopTask(msg.taskId);
        break;
      case "interrupt":
        await q?.interrupt();
        break;
      case "permission_response": {
        const resolve = pending.get(msg.id);
        if (resolve) { pending.delete(msg.id); resolve(msg.response); }
        break;
      }
      case "mcp_result": {
        const reply = mcpCalls.get(msg.id);
        if (reply) { mcpCalls.delete(msg.id); reply(msg.result); }
        break;
      }
      case "set_model":
        await q?.setModel(msg.model);
        // Once it's switched (which can take a moment): the level carries
        // over only as far as the new model has it.
        await reportEffort(msg.base === true);
        break;
      case "set_effort":
        // Session only, as the model: nothing is written to the user's
        // settings. Then what's in effect, which isn't always the level
        // asked for (a model without it, an organization's limit).
        try {
          await q?.applyFlagSettings({ effortLevel: msg.effort });
        } finally {
          await reportEffort();
        }
        break;
      case "get_effort":
        await reportEffort(msg.base === true);
        break;
      case "set_permission_mode":
        try {
          // The mode now in effect, which isn't always the one asked for
          // (absent when Claude Code doesn't say: the request stands).
          const r = await q?.setPermissionMode(msg.mode);
          if (r?.mode) out({ type: "permission_mode_set", mode: r.mode, requested: msg.mode });
        } catch (e) {
          // Refused: Toasty puts its menu back to the mode still in effect.
          out({ type: "permission_mode_refused", mode: msg.mode, previous: msg.previous, message: String(e?.message ?? e) });
        }
        break;
      case "set_mcp_servers": {
        // Settings ▸ Browser changed mid-session: replaces Toasty's servers
        // (empty removes them).
        const servers = {};
        for (const def of msg.servers ?? []) servers[def.name] = relayServer(def);
        await q?.setMcpServers(servers);
        break;
      }
      case "context_usage": {
        // What /context shows: how full the context window is.
        const usage = await q?.getContextUsage({ detail: "summary" });
        if (usage) {
          out({ type: "context_usage", usage: {
            totalTokens: usage.totalTokens, maxTokens: usage.maxTokens, percentage: usage.percentage,
            model: usage.model,
            categories: (usage.categories ?? []).map((c) => ({ name: c.name, tokens: c.tokens, kind: c.kind })),
          } });
        }
        break;
      }
      case "remote_control": {
        // Same request as /remote-control in the CLI.
        try {
          const r = await q?.enableRemoteControl(msg.enabled === true);
          out({ type: "remote_control", enabled: msg.enabled === true,
                sessionURL: r?.session_url, connectURL: r?.connect_url });
        } catch (e) {
          out({ type: "remote_control", enabled: false, error: String(e?.message ?? e) });
        }
        break;
      }
    }
  } catch (e) {
    out({ type: "error", message: String(e?.message ?? e) });
  }
}

// One JSON message per line, and a line ends at "\n" only. (Not
// node:readline: it also ends a line at U+2028 and U+2029, which JSON allows
// unescaped inside a string. A prompt holding one, e.g. text pasted from an
// app that uses line separators, arrived as fragments that didn't parse.)
process.stdin.setEncoding("utf8");
let partial = [];
process.stdin.on("data", (chunk) => {
  let from = 0;
  for (let at; (at = chunk.indexOf("\n", from)) >= 0; from = at + 1) {
    partial.push(chunk.slice(from, at));
    const line = partial.join("");
    partial = [];
    if (line) handle(line);
  }
  if (from < chunk.length) partial.push(chunk.slice(from));
});
process.stdin.on("end", () => {
  // Toasty closed the tab or quit: end the session cleanly.
  closed = true;
  wake?.();
  for (const resolve of pending.values()) resolve({ behavior: "deny", message: "Cancelled", interrupt: true });
  pending.clear();
  setTimeout(() => process.exit(0), 2000);
});
