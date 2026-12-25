import Foundation

public enum ModeClassifier {
    public static func mode(for event: HookEvent) -> AgentMode? {
        let raw = event.raw
        // An interrupted turn is inactive, but it has not completed its work.
        if event.eventName == "Interrupt" { return .idleReady }

        switch event.eventName {
        // Codex handles a failed call itself, so it needs no attention.
        case "PostToolUseFailure" where event.provider == "codex":
            return .working
        case "PostToolUseFailure", "StopFailure":
            return .blockedError
        case "PermissionRequest":
            return .waitingForInput
        case "Notification":
            return notificationMode(raw: raw)
        case "PreToolUse":
            return isQuestionTool(provider: event.provider, toolName: event.toolName) ? .waitingForInput : .toolRunning
        case "PostToolUse" where event.provider == "codex":
            return queuedQuestion(event) ? .waitingForInput : .working
        case "PostToolUse":
            return toolFailed(raw: raw) ? .blockedError : .working
        // Claude can compact an idle session without starting a turn, which left the row on Working.
        case "PreCompact", "PostCompact":
            return event.provider == "claude" ? nil : .working
        case "UserPromptSubmit", "PreInvocation", "SubagentStart", "PermissionResolved":
            return .working
        case "Stop" where raw["plan_review"] == .bool(true):
            return .waitingForInput
        // Antigravity ends a turn while its background work still runs.
        case "Stop" where raw["fully_idle"] == .bool(false):
            return .working
        case "Stop", "SubagentStop", "SessionEnd":
            return .completed
        case "SessionStart":
            return .idleReady
        default:
            return nil
        }
    }

    // MARK: Questions

    static func isQuestionTool(provider: String, toolName: String?) -> Bool {
        guard let toolName else { return false }
        switch provider {
        case "claude": return toolName == "AskUserQuestion"
        case "codex": return codexQuestionTools.contains(codexToolName(toolName))
        case "antigravity": return toolName == "ask_question" || toolName == "ask_permission"
        default: return false
        }
    }

    private static let codexAsyncQuestionTool = "request_user_input_async"
    private static let codexQuestionTools: Set<String> = ["request_user_input", codexAsyncQuestionTool]

    /// Codex may prefix a tool with its namespace, as in `functions.request_user_input`.
    private static func codexToolName(_ name: String) -> String {
        name.split(separator: ".", omittingEmptySubsequences: false).last.map(String.init) ?? name
    }

    /// The async question tool returns as soon as the question is queued, not when it is answered.
    private static func queuedQuestion(_ event: HookEvent) -> Bool {
        guard let name = event.toolName, codexToolName(name) == codexAsyncQuestionTool else { return false }
        let response = event.raw["tool_response"]
        let object = response?.stringValue.flatMap { try? JSONValue.parse($0) } ?? response
        return object?["accepted"] == .bool(true)
    }

    // MARK: Notifications

    /// Only the type counts, never the message text. `idle_prompt` means the agent sits at its
    /// input prompt; other types, such as `auth_success`, are informational and ignored.
    private static let inputNotificationTypes: Set<String> = [
        "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input", "idle_prompt",
    ]

    public static func notificationMode(raw: JSONObject) -> AgentMode? {
        let type = PyText.strip(raw["notification_type"]?.stringValue ?? "").lowercased()
        return inputNotificationTypes.contains(type) ? .waitingForInput : nil
    }

    // MARK: Tool failures

    /// A string `exit_code`, even "0", counts as failed, as in Python.
    public static func toolResponseLooksFailed(_ value: JSONValue?) -> Bool {
        switch value {
        case .object(let response)?:
            if response["interrupted"] == .bool(true) { return true }
            if response["success"] == .bool(false) { return true }
            switch response["exit_code"] {
            case nil, .null?, .bool(false)?:
                // Python: `exit_code not in (None, 0)`, and False == 0.
                return false
            case .number(let literal)?:
                return Double(literal).map { $0 != 0 } ?? true
            default:
                return true
            }
        case .string(let text)?:
            let lowered = text.lowercased()
            return PyText.contains(lowered, "exit code: 1") || PyText.contains(lowered, "traceback")
        default:
            return false
        }
    }

    public static func toolFailed(raw: JSONObject) -> Bool {
        if let precomputed = raw["tool_response_failed"]?.boolValue { return precomputed }
        return toolResponseLooksFailed(raw["tool_response"])
    }
}
