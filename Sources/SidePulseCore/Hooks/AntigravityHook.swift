import Foundation

/// Antigravity's hooks send their own camelCase payload and expect a JSON reply on stdout.
enum AntigravityHook {
    /// "allow" keeps Antigravity's normal permission checks ("auto_approve" would skip them), and versions before
    /// 1.5.30 deny every tool call on a reply without a decision.
    static func reply(event: String?) -> String {
        event == "PreToolUse" ? #"{"decision":"allow"}"# : "{}"
    }

    /// The payload in the shape the other agents send, or nil when it names no conversation or an unknown event.
    static func normalized(_ raw: JSONObject, event: String?) -> JSONObject? {
        guard let event = event ?? PyText.nonEmptyString(raw["hookEventName"]),
              HookProvider.antigravity.events.contains(event),
              let conversation = PyText.nonEmptyString(raw["conversationId"]) else { return nil }
        // A subagent has its own conversation under the one the user started.
        let root = PyText.nonEmptyString(raw["rootConversationId"]) ?? conversation
        let isSubagent = root != conversation

        var payload: JSONObject = ["hook_event_name": .string(event), "session_id": .string(root),
                                   "agent_origin": .string(origin(transcriptPath: raw["transcriptPath"]?.stringValue))]
        if isSubagent { payload["agent_id"] = .string(conversation) }
        payload["cwd"] = [raw["cwd"], raw["workspacePaths"]?.arrayValue?.first].lazy
            .compactMap(PyText.nonEmptyString).first.map(JSONValue.string)
        let error = PyText.nonEmptyString(raw["error"])

        switch event {
        case "SessionStart" where isSubagent:
            payload["hook_event_name"] = .string("SubagentStart")
        case "PreInvocation":
            // It runs before every model call, and only the first one of a turn follows a new prompt.
            if raw["invocationNum"]?.intValue ?? 0 == 0 { payload["prompt"] = raw["lastUserInput"] }
        case "PreToolUse", "PostToolUse":
            payload["tool_name"] = raw["toolCall"]?["name"]
            if event == "PostToolUse", let error {
                payload["hook_event_name"] = .string("PostToolUseFailure")
                payload["error_details"] = .string(error)
            }
        case "Stop":
            let reason = (raw["terminationReason"]?.stringValue ?? "").uppercased()
            if reason == "USER_CANCELED" {
                payload["hook_event_name"] = .string("Interrupt")
            } else if error != nil || reason == "ERROR" || reason.hasPrefix("MAX_") {
                payload["hook_event_name"] = .string("StopFailure")
                payload["error_details"] = .string(error ?? reason)
            } else if raw["fullyIdle"] == .bool(false) {
                payload["fully_idle"] = .bool(false)
            } else if isSubagent {
                payload["hook_event_name"] = .string("SubagentStop")
            }
        default:
            break
        }
        return payload
    }

    /// Each Antigravity product keeps its conversations in a directory of its own.
    private static func origin(transcriptPath: String?) -> String {
        let parts = (transcriptPath ?? "").components(separatedBy: "/brain/")
        switch parts.count > 1 ? parts.dropLast().joined(separator: "/brain/").split(separator: "/").last : nil {
        case "antigravity": return "Antigravity App"
        case "antigravity-cli": return "Antigravity CLI"
        case "antigravity-ide": return "Antigravity IDE"
        default: return "Antigravity"
        }
    }
}
