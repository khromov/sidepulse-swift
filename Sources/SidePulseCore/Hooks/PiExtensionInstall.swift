import Foundation

/// Pi has no shell-hook config, so SidePulse owns one global extension that turns Pi's events into `hook-log` records.
public enum PiExtensionInstaller: AgentPluginInstaller {
    public static let provider = HookProvider.pi

    /// The first version with every event the extension needs; `ui_prompt_start` was the last to arrive.
    static let minimumVersion = "0.84.4"

    /// `~/.pi/agent/bin` is where Pi's install script puts it, and the LaunchAgent's PATH may lack it.
    static func findPiBinary(paths: SidePulsePaths) -> String? {
        findBinary("pi", firstIn: paths.home.appendingPathComponent(".pi/agent/bin"), paths: paths)
    }

    public static func versionProblem(paths: SidePulsePaths) -> String? {
        guard let binary = findPiBinary(paths: paths), let version = version(of: binary),
              version.compare(minimumVersion, options: .numeric) == .orderedAscending else { return nil }
        return "Pi \(version) does not report every state to the SidePulse extension; update to Pi \(minimumVersion) or later"
    }

    /// Pi awaits its extensions' handlers, so they only queue a record; they never throw, change what Pi does or
    /// write to stdout.
    public static func source(cliPath: String) -> String {
        let cli = JSONValue.string(cliPath).serialized()
        return #"""
        // Managed by SidePulse: `sidepulse install pi` rewrites this file and `sidepulse uninstall pi` deletes it.
        \#(marker)
        import { spawn, spawnSync } from "node:child_process"

        \#(cliLinePrefix)\#(cli)
        const ORIGIN = { agent_origin: "Pi" }
        // Pi loads this file again for every session, so the queue is per process; the key changes with its shape
        // because `/reload` can replace a copy of an older version.
        const S = (globalThis.__sidepulsePi1 ??= { queue: [], running: undefined })
        \#(queueConstants)

        \#(queueFunctions(oneShotCommand: "pi -p"))

        function text(message) {
          const blocks = Array.isArray(message?.content) ? message.content : []
          return blocks.filter((block) => block.type === "text").map((block) => block.text).join("\n\n")
        }

        export default function (pi) {
          let parent, typed, prompt, last, busy = false, waiting = false, compacting = false
          const tools = new Map()

          function on(name, handler) {
            pi.on(name, (event, ctx) => { try { handler(event, ctx) } catch {} })
          }

          function base(ctx, name) {
            const id = ctx.sessionManager.getSessionId()
            return {
              hook_event_name: name, session_id: parent ?? id, cwd: ctx.cwd,
              ...(parent ? { agent_id: id } : { session_title: cut(ctx.sessionManager.getSessionName(), 1000) }),
            }
          }

          on("session_start", (event, ctx) => {
            // Subagent extensions run another Pi, or another session in this one, which reports under the session that
            // started it; a Pi with its own terminal UI is the user's, wherever it was started.
            const id = ctx.sessionManager.getSessionId(), outer = process.env.SIDEPULSE_PI_SESSION
            parent = ctx.mode !== "tui" && outer && outer !== id ? outer : undefined
            if (parent) return
            process.env.SIDEPULSE_PI_SESSION = id
            if (event.reason !== "reload") send(base(ctx, "SessionStart"))
          })

          on("session_shutdown", (event, ctx) => {
            if (!parent) delete process.env.SIDEPULSE_PI_SESSION
            if (busy) send(base(ctx, "Interrupt"))
          })

          on("session_info_changed", (event, ctx) => {
            if (!parent && event.name) send({ ...base(ctx, "SessionRenamed"), session_title: cut(event.name, 1000) })
          })

          // The prompt of a run has its skills and templates expanded, which makes a poor title.
          on("input", (event) => {
            if (!event.streamingBehavior) typed = event.text
          })

          on("before_agent_start", (event) => {
            prompt = event.prompt === undefined ? undefined : typed ?? event.prompt
            typed = undefined
          })

          on("agent_start", (event, ctx) => {
            // A retry or a queued message starts the agent again within the same run.
            if (busy) return
            busy = true
            last = undefined
            tools.clear()
            send({ ...base(ctx, parent ? "SubagentStart" : "UserPromptSubmit"), prompt: cut(prompt, 8000) })
          })

          on("message_end", (event) => {
            if (event.message.role === "assistant") last = event.message
          })

          on("agent_settled", (event, ctx) => {
            if (event.aborted || last?.stopReason === "aborted") send(base(ctx, "Interrupt"))
            else if (last?.stopReason === "error") send({ ...base(ctx, "StopFailure"), error_details: cut(last.errorMessage, 1000) })
            else send({ ...base(ctx, parent ? "SubagentStop" : "Stop"), last_assistant_message: cut(text(last), 4000) })
            busy = waiting = false
            last = undefined
          })

          on("tool_execution_start", (event, ctx) => {
            // A tool that calls other tools stays the running one.
            if (event.parentToolCallId) return
            tools.set(event.toolCallId, event.toolName)
            if (waiting) return
            // Only the shell command is kept, because other tool inputs can hold whole files.
            const command = event.args?.command
            send({
              ...base(ctx, "PreToolUse"), tool_name: event.toolName,
              ...(typeof command === "string" ? { tool_input: { command: cut(command, 4000) } } : {}),
            })
          })

          on("tool_execution_end", (event, ctx) => {
            // The row stays on Tool Running until the last parallel tool ends, and on Ask until the dialog closes.
            if (!tools.delete(event.toolCallId) || tools.size || waiting) return
            send({ ...base(ctx, event.isError ? "PostToolUseFailure" : "PostToolUse"), tool_name: event.toolName })
          })

          // Outside a run, a dialog comes from a command the user just typed, and no run would follow to end the Ask.
          on("ui_prompt_start", (event, ctx) => {
            if (!busy) return
            waiting = true
            const title = event.title?.trim().split("\n")[0]
            send({
              ...base(ctx, "PermissionRequest"), tool_name: [...tools.values()].at(-1),
              message: title ? cut(`Pi is asking: ${title}`, 4000) : "Pi is asking a question",
            })
          })

          on("ui_prompt_end", (event, ctx) => {
            if (!waiting) return
            waiting = false
            send(base(ctx, "PermissionResolved"))
          })

          on("session_before_compact", (event, ctx) => {
            compacting = true
            send(base(ctx, "PreCompact"))
          })

          // `/compact` starts no run, so its own end has to take the row off Working.
          function compacted(event, ctx, name) {
            // "Nothing to compact" fails without having started.
            if (!compacting) return
            compacting = false
            if (busy || event.reason !== "manual") send(base(ctx, "PostCompact"))
            else send({ ...base(ctx, name), error_details: cut(event.errorMessage, 1000) })
          }

          on("session_compact", (event, ctx) => compacted(event, ctx, parent ? "SubagentStop" : "Stop"))
          on("session_compact_failed", (event, ctx) => compacted(event, ctx, event.aborted ? "Interrupt" : "StopFailure"))
        }

        """#
    }
}
