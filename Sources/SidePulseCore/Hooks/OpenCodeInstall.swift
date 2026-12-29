import Foundation

/// OpenCode has no shell-hook config, so SidePulse owns one global plugin file that turns OpenCode's
/// event stream into `hook-log` records.
public enum OpenCodePluginInstaller: AgentPluginInstaller {
    public static let provider = HookProvider.opencode

    /// `~/.opencode/bin` is where OpenCode's install script puts it, and the LaunchAgent's PATH may lack it.
    public static func findOpenCodeBinary(paths: SidePulsePaths) -> String? {
        findBinary("opencode", firstIn: paths.home.appendingPathComponent(".opencode/bin"), paths: paths)
    }

    /// OpenCode 1.x expects a different plugin shape and would fail to load this one.
    public static func versionProblem(paths: SidePulsePaths) -> String? {
        guard let binary = findOpenCodeBinary(paths: paths), let version = version(of: binary),
              let major = Int(version.prefix { $0 != "." }), major < 2 else { return nil }
        return "OpenCode \(version) cannot load the SidePulse plugin; update to OpenCode 2 or later"
    }

    /// The plugin subscribes to OpenCode's buffered event stream instead of its awaited tool hooks, so it
    /// never slows OpenCode down; it never throws and never writes to stdout.
    public static func source(cliPath: String) -> String {
        let cli = JSONValue.string(cliPath).serialized()
        return #"""
        // Managed by SidePulse: `sidepulse install opencode` rewrites this file and `sidepulse uninstall opencode` deletes it.
        \#(marker)
        import { spawn, spawnSync } from "node:child_process"

        \#(cliLinePrefix)\#(cli)
        const ORIGIN = { agent_origin: "OpenCode", agent_origin_kind: "opencode", agent_origin_source: "plugin", agent_origin_confidence: "explicit" }
        // OpenCode loads this module once per project directory and every copy sees every event, so state is per process;
        // the key changes with the state's shape because a copy of an older version can still be loaded.
        const S = (globalThis.__sidepulseOpenCode3 ??= { seen: new Set(), sessions: new Map(), tools: new Map(), queue: [], running: undefined })
        \#(queueConstants)

        function bounded(collection, max) {
          for (const key of collection.keys()) { if (collection.size <= max) break; collection.delete(key) }
        }

        \#(queueFunctions(oneShotCommand: "opencode run"))

        function pause(ms, signal) {
          return new Promise((resolve) => {
            const done = () => { clearTimeout(timer); signal.removeEventListener("abort", done); resolve() }
            const timer = setTimeout(done, ms)
            timer.unref?.()
            signal.addEventListener("abort", done)
          })
        }

        // Re-inserting keeps the map in least-recently-used order, so the bound drops idle sessions first.
        function session(id) {
          const s = S.sessions.get(id) ?? { text: [], waiting: new Set() }
          S.sessions.delete(id)
          S.sessions.set(id, s)
          bounded(S.sessions, 500)
          return s
        }

        // Subagent sessions report under their root session, like Claude subagents.
        function base(id, name) {
          const s = session(id)
          let root = id
          for (let depth = 0; S.sessions.get(root)?.parent && depth < 8; depth++) root = S.sessions.get(root).parent
          return { hook_event_name: name, session_id: root, cwd: s.dir, ...(root === id ? {} : { agent_id: id, agent_type: s.agent }) }
        }

        function tool(callID) {
          const t = S.tools.get(callID) ?? {}
          return { tool_name: t.name, ...(t.command === undefined ? {} : { tool_input: { command: t.command } }) }
        }

        // The row leaves Ask only once none of the session's prompts is open.
        function answered(id, s, prompt) {
          if (s.waiting.delete(prompt) && !s.waiting.size) send(base(id, "PermissionResolved"))
        }

        // Streaming events such as session.text.delta arrive per token and have no handler, so they cost nothing.
        const on = {
          __proto__: null,
          "session.created"(d, id, s) {
            Object.assign(s, { parent: d.parentID, agent: d.agent })
            if (!d.parentID) send(base(id, "SessionStart"))
          },
          "session.inbox.enqueued"(d, id, s) {
            if (d.item?.type !== "user" || s.parent) return
            const prompt = cut(d.item.payload?.text, 8000)
            if (s.busy) send({ ...base(id, "UserPromptSubmit"), prompt })
            else s.prompt = prompt
          },
          "session.execution.started"(d, id, s) {
            send({ ...base(id, s.parent ? "SubagentStart" : "UserPromptSubmit"), prompt: s.prompt })
            Object.assign(s, { busy: true, prompt: undefined, text: [], message: undefined })
            s.waiting.clear()
          },
          "session.text.ended"(d, id, s) {
            if (s.message !== d.assistantMessageID) Object.assign(s, { message: d.assistantMessageID, text: [] })
            s.text[d.ordinal ?? s.text.length] = d.text
          },
          "session.tool.input.started"(d) {
            S.tools.set(d.id, { name: d.name })
            bounded(S.tools, 500)
          },
          "session.tool.called"(d, id) {
            // Only the shell command is kept, because other tool inputs can hold whole files.
            const command = typeof d.input?.command === "string" ? cut(d.input.command, 4000) : undefined
            S.tools.set(d.id, { ...S.tools.get(d.id), command })
            send({ ...base(id, "PreToolUse"), ...tool(d.id) })
          },
          "session.tool.success"(d, id) {
            const { exit, status } = d.metadata ?? {}
            const response = typeof exit === "number" ? { exit_code: exit } : status === "timeout" || status === "killed" ? { interrupted: true } : undefined
            send({ ...base(id, "PostToolUse"), ...tool(d.id), tool_response: response })
            S.tools.delete(d.id)
          },
          "session.tool.failed"(d, id) {
            send({ ...base(id, "PostToolUseFailure"), ...tool(d.id), error: cut(d.error?.message, 1000) })
            S.tools.delete(d.id)
          },
          "permission.asked"(d, id, s) {
            s.waiting.add(d.id)
            send({ ...base(id, "PermissionRequest"), ...tool(d.source?.id), message: cut(`OpenCode needs permission: ${d.action} ${(d.resources ?? []).join(", ")}`, 4000) })
          },
          "form.created"(d, id, s) {
            s.waiting.add(d.form.id)
            send({ ...base(id, "PermissionRequest"), ...tool(d.form.metadata?.tool?.id), message: cut(`OpenCode is asking: ${d.form.fields?.[0]?.description ?? d.form.title}`, 4000) })
          },
          "permission.replied"(d, id, s) { answered(id, s, d.requestID) },
          "form.replied"(d, id, s) { answered(id, s, d.id) },
          "form.cancelled"(d, id, s) { answered(id, s, d.id) },
          "session.renamed"(d, id, s) {
            if (!s.parent && d.title) send({ ...base(id, "SessionRenamed"), session_title: cut(d.title, 1000) })
          },
          "session.compaction.started"(d, id) {
            send(base(id, "PreCompact"))
          },
          "session.compaction.ended"(d, id) {
            send(base(id, "PostCompact"))
          },
          "session.execution.succeeded"(d, id, s) {
            send({ ...base(id, s.parent ? "SubagentStop" : "Stop"), last_assistant_message: s.text.filter(Boolean).join("\n\n").slice(-1000000) })
            Object.assign(s, { busy: false, text: [], message: undefined })
            s.waiting.clear()
          },
          "session.execution.failed"(d, id, s) {
            s.busy = false
            s.waiting.clear()
            send({ ...base(id, "StopFailure"), error: cut(d.error?.type, 1000), error_details: cut(d.error?.message, 1000) })
          },
          "session.execution.interrupted"(d, id, s) {
            // The run that replaced it reports its own state.
            if (d.reason === "superseded") return
            s.busy = false
            s.waiting.clear()
            send({ ...base(id, "Interrupt"), reason: d.reason })
          },
          // Deleting an old session from OpenCode's list must not show it as a finished session.
          "session.deleted"(d, id, s, known) {
            if (known && !s.parent) send(base(id, "SessionEnd"))
            // A deleted subagent can never answer the prompts it left open.
            else if (s.waiting.size) send(base(id, "SubagentStop"))
            S.sessions.delete(id)
          },
        }

        function handle(ev) {
          const handler = on[ev?.type], d = ev?.data ?? {}, id = d.sessionID ?? d.form?.sessionID
          if (!handler || !id || !ev.id || S.seen.has(ev.id)) return
          S.seen.add(ev.id)
          bounded(S.seen, 2000)
          try {
            const known = S.sessions.has(id), s = session(id)
            s.dir = d.location?.directory ?? s.dir ?? ev.location?.directory
            handler(d, id, s, known)
          } catch {}
        }

        // OpenCode's event stream fails when a consumer falls behind, so it is reopened after a pause that grows to 30 s.
        async function listen(ctx, signal) {
          let delay = 500
          while (!signal.aborted) {
            try {
              for await (const ev of ctx.event.subscribe({ signal })) {
                delay = 500
                handle(ev)
              }
            } catch {}
            if (!signal.aborted) await pause(delay, signal)
            delay = Math.min(delay * 2, 30000)
          }
        }

        export default {
          id: "sidepulse",
          async setup(ctx) {
            const abort = new AbortController()
            listen(ctx, abort.signal).catch(() => {})
            return () => abort.abort()
          },
        }

        """#
    }
}
