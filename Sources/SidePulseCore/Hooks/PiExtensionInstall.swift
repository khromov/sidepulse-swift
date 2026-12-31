import Foundation

/// Pi has no shell-hook config, so SidePulse owns one global extension that turns Pi's events into `hook-log` records.
public enum PiExtensionInstaller: AgentPluginInstaller {
    public static let provider = HookProvider.pi

    /// Older versions do not say that a run was aborted, so one canceled between retries would show as failed.
    static let minimumVersion = "1.1.0"

    /// Pi's install script puts it in the agent directory's `bin`, and the LaunchAgent's PATH may lack it.
    static func findPiBinary(paths: SidePulsePaths) -> String? {
        findBinary("pi", firstIn: paths.piAgentDir.appendingPathComponent("bin"), paths: paths)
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
        // Pi loads this file again for every session, so this state is per process; the key changes with its shape
        // because `/reload` can replace a copy of an older version.
        const S = (globalThis.__sidepulsePi1 ??= { queue: [], running: undefined, runs: new Map(), root: undefined })
        \#(queueConstants)

        \#(queueFunctions(oneShotCommand: "pi -p"))

        function text(message) {
          const blocks = Array.isArray(message?.content) ? message.content : []
          return blocks.filter((block) => block.type === "text").map((block) => block.text).join("\n\n")
        }

        // Ctrl-C ends `pi -p` without a shutdown or exit event, so the open runs are reported here. The signal is always
        // sent again, because Pi's signal-exit library ignored the first one while this listener was there too.
        function interrupted() {
          for (const record of S.runs.values()) send(record)
          flush()
          process.kill(process.pid, "SIGINT")
        }

        // A program that embeds Pi can dispose a session without a shutdown event, and it must not adopt the next one.
        function disposed(id) {
          if (S.root?.id !== id) return false
          try { S.root.ctx.cwd; return false } catch { return true }
        }

        export default function (pi) {
          let parent, known = false, typed, prompt, last, starting = false, busy = false, waiting = false, compacting = false
          const tools = new Map()

          function on(name, handler) {
            pi.on(name, (event, ctx) => { try { handler(event, ctx) } catch {} })
          }

          // Subagent extensions run another Pi, or another session in this one, which reports under the session that
          // started it; a Pi with its own terminal UI is the user's, wherever it was started.
          function identify(ctx) {
            if (known) return
            known = true
            const outer = process.env.SIDEPULSE_PI_SESSION
            if (ctx.mode !== "tui" && outer && outer !== ctx.sessionManager.getSessionId() && !disposed(outer)) parent = outer
          }

          // Identifies the session on first use, because one started through Pi's SDK may get no `session_start`.
          function base(ctx, name, childName = name) {
            identify(ctx)
            const id = ctx.sessionManager.getSessionId()
            return {
              hook_event_name: parent ? childName : name, session_id: parent ?? id, cwd: ctx.cwd,
              ...(parent ? { agent_id: id } : { session_title: cut(ctx.sessionManager.getSessionName(), 1000) }),
            }
          }

          function opened(ctx) {
            S.runs.set(ctx.sessionManager.getSessionId(), base(ctx, "Interrupt"))
          }

          function closed(ctx) {
            return S.runs.delete(ctx.sessionManager.getSessionId())
          }

          on("session_start", (event, ctx) => {
            identify(ctx)
            if (parent) return
            S.root = { id: ctx.sessionManager.getSessionId(), ctx }
            process.env.SIDEPULSE_PI_SESSION = S.root.id
            // Only in Pi itself, because a program that embeds Pi may handle Ctrl-C in its own way.
            if (process.env.PI_CODING_AGENT && ctx.mode !== "tui" && !S.watching) {
              S.watching = true
              process.once("SIGINT", interrupted)
            }
            if (event.reason !== "reload") send(base(ctx, "SessionStart"))
          })

          on("session_shutdown", (event, ctx) => {
            if (!parent) { delete process.env.SIDEPULSE_PI_SESSION; S.root = undefined }
            if (closed(ctx)) send(base(ctx, "Interrupt"))
          })

          on("session_info_changed", (event, ctx) => {
            identify(ctx)
            if (!parent && event.name) send({ ...base(ctx, "SessionRenamed"), session_title: cut(event.name, 1000) })
          })

          // The prompt of a run has its skills and templates expanded, which makes a poor title.
          on("input", (event) => {
            if (!event.streamingBehavior) { typed = event.text; starting = true }
          })

          on("before_agent_start", (event) => {
            prompt = event.prompt === undefined ? undefined : typed ?? event.prompt
            typed = undefined
            starting = true
          })

          on("agent_start", (event, ctx) => {
            // A retry or a queued message starts the agent again within the same run.
            if (busy) return
            busy = true
            starting = false
            last = undefined
            tools.clear()
            opened(ctx)
            send({ ...base(ctx, "UserPromptSubmit", "SubagentStart"), prompt: cut(prompt, 8000) })
          })

          on("message_end", (event) => {
            if (event.message.role === "assistant") last = event.message
          })

          on("agent_settled", (event, ctx) => {
            if (event.aborted || last?.stopReason === "aborted") send(base(ctx, "Interrupt"))
            else if (last?.stopReason === "error") send({ ...base(ctx, "StopFailure"), error_details: cut(last.errorMessage, 1000) })
            else send({ ...base(ctx, "Stop", "SubagentStop"), last_assistant_message: cut(text(last), 4000) })
            busy = starting = waiting = false
            closed(ctx)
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
            // The row stays on Tool Running until the last parallel tool ends, which then decides the state as it does
            // for other agents, and on Ask until the dialog closes.
            if (!tools.delete(event.toolCallId) || tools.size || waiting) return
            send({ ...base(ctx, event.isError ? "PostToolUseFailure" : "PostToolUse"), tool_name: event.toolName })
          })

          // Outside a run, or the start of one, a dialog comes from a command the user just typed, and no run would
          // follow to end the Ask.
          on("ui_prompt_start", (event, ctx) => {
            if (!busy && (!starting || ctx.isIdle())) return
            waiting = true
            opened(ctx)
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
            opened(ctx)
            send(base(ctx, "PreCompact"))
          })

          // `/compact` starts no run, so its own end has to take the row off Working.
          function compacted(event, ctx, name, childName) {
            // "Nothing to compact" fails without having started.
            if (!compacting) return
            compacting = false
            if (busy || event.reason !== "manual") return send(base(ctx, "PostCompact"))
            closed(ctx)
            send({ ...base(ctx, name, childName), error_details: cut(event.errorMessage, 1000) })
          }

          on("session_compact", (event, ctx) => compacted(event, ctx, "Stop", "SubagentStop"))
          on("session_compact_failed", (event, ctx) => compacted(event, ctx, event.aborted ? "Interrupt" : "StopFailure"))
        }

        """#
    }
}
