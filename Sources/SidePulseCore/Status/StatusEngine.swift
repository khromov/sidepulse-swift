import Foundation

public struct MonitorConfig: Sendable, Equatable {
    public var staleAfter: TimeInterval
    public var retention: TimeInterval

    public init(staleAfter: TimeInterval = 3600, retention: TimeInterval = 172_800) {
        self.staleAfter = staleAfter; self.retention = retention
    }
}

/// Not thread-safe, so callers must serialize access. Events are applied in the
/// order they are ingested, except that one logged shortly before its row's last
/// update is dropped as late (see `lateEventWindow`).
public final class StatusEngine {
    public var config: MonitorConfig
    public private(set) var statuses: [String: AgentStatus] = [:]

    private let codexTitle: ((String) -> String?)?
    private var metadataBySession: [String: StatusMetadata] = [:]
    private var metadataByStatus: [String: StatusMetadata] = [:]
    private var pending: [String: Set<String>] = [:]
    private var backgroundTasks: [String: Set<String>] = [:]
    /// Codex sessions the user never started, by the time they were last seen.
    private var internalSessions: [String: Date] = [:]
    /// When a session ended without having been used, because an older saved row or a repeated SessionEnd would
    /// otherwise bring its row back.
    private(set) var unusedEnds: [String: Date] = [:]
    private(set) var approvals = CodexApprovalTracker()

    /// The socket server stops waiting for a stalled message after about 0.25 s, so it
    /// can arrive after newer events; the bound keeps a backward clock jump from
    /// freezing a row.
    static let lateEventWindow: TimeInterval = 5

    /// Codex desktop's background helper sessions (suggestions, safety checks) use
    /// these prompts and must not show as rows.
    static let codexHelperPrompts = [
        "generate 0 to 3 hyperpersonalized suggestions",
        "you are an expert at upholding safety and compliance standards",
    ]

    public init(config: MonitorConfig = MonitorConfig(), codexTitle: ((String) -> String?)? = nil) {
        self.config = config
        self.codexTitle = codexTitle
    }

    @discardableResult
    public func ingest(_ event: HookEvent) -> AgentStatus? {
        if dropInternalSession(event) { return nil }
        // Metadata is updated even when the event is dropped below.
        let metadata = updateMetadata(for: event)
        if event.eventName == "SessionRenamed" { return relabelRows(after: event) }
        if isLate(event) {
            // The command has finished either way, so its prompt must not stay sticky.
            if ["PostToolUse", "PostToolUseFailure", "PermissionResolved"].contains(event.eventName) {
                trackPendingPermissions(event)
            }
            return nil
        }
        guard let status = makeStatus(for: event, metadata: metadata) else { return nil }
        trackPendingPermissions(event)
        completeFinishedSubagents(after: event)
        let key = status.agentID
        if endUnusedSession(event) { return nil }
        let notificationType = PyText.strip(PyText.str(event.raw["notification_type"])).lowercased()
        if Self.shouldIgnoreTransition(from: statuses[key], to: status, pending: pending[key] ?? [],
                                       notificationType: notificationType) { return nil }
        let row = uncoveringPrompt(status)
        statuses[key] = row
        return row
    }

    /// Done would announce work nobody did when nothing happened since the session opened.
    private func endUnusedSession(_ event: HookEvent) -> Bool {
        let key = event.statusKey
        guard event.eventName == "SessionEnd",
              statuses[key].map({ $0.eventName == "SessionStart" }) ?? (unusedEnds[key] != nil) else { return false }
        statuses[key] = nil
        unusedEnds[key] = event.loggedAt
        return true
    }

    /// A question hides a command prompt of its session that is still open, so answering it brings that one back.
    private func uncoveringPrompt(_ status: AgentStatus) -> AgentStatus {
        guard status.mode != .waitingForInput, let prompt = pending[status.agentID]?.min(),
              ModeClassifier.isQuestionTool(provider: status.provider, toolName: status.toolName) else { return status }
        var row = status
        row.mode = .waitingForInput
        row.eventName = "PermissionRequest"
        row.toolName = prompt.split(separator: "\u{0}").first.map(String.init)
        return row
    }

    @discardableResult
    public func ingest(provider: String, line: JSONObject, now: Date = Date()) -> AgentStatus? {
        guard let event = EventParser.parseRecord(provider: provider, object: line, now: now) else { return nil }
        return ingest(event)
    }

    private func isLate(_ event: HookEvent) -> Bool {
        guard let row = statuses[event.statusKey] else { return false }
        let lag = row.updatedAt.timeIntervalSince(event.loggedAt)
        return lag > 0 && lag <= Self.lateEventWindow
    }

    public func load(_ restored: [AgentStatus]) {
        for var status in restored {
            if status.provider == "codex", !status.isSubagent,
               let sessionID = status.sessionID, let title = codexSessionTitle(sessionID) {
                status.displayName = DisplayNames.displayName(
                    project: DisplayNames.projectName(cwd: status.cwd), title: title,
                    short: DisplayNames.shortID(sessionID), fallback: status.displayName)
            }
            statuses[status.agentID] = status
            seedMetadata(from: status)
        }
    }

    /// Transition rules are not reapplied because the scan already applied them to
    /// events this engine never saw.
    @discardableResult
    public func reconcile(with recovered: [AgentStatus]) -> Bool {
        var changed = false
        for var status in recovered {
            let current = statuses[status.agentID]
            if let current, status.updatedAt < current.updatedAt { continue }
            // The log knows nothing of an acknowledgement.
            if let current, current.acknowledged, status.updatedAt.timeIntervalSince(current.updatedAt) < 0.001 { continue }
            relabelWithKnownTitle(&status)
            if status != current {
                statuses[status.agentID] = status
                seedMetadata(from: status)
                changed = true
            }
        }
        return changed
    }

    /// Restores the scan's pending prompts only where the row is still that same
    /// PermissionRequest, so a newer row is never held on Ask by an old prompt.
    @discardableResult
    public func reconcile(with recovery: LogRecovery) -> Bool {
        internalSessions.merge(recovery.internalSessions) { max($0, $1) }
        let discarded = discardInternalSessions()
        let ended = discardUnusedSessions(endedAt: recovery.unusedEnds)
        let changed = reconcile(with: recovery.statuses) || discarded || ended
        let scanned = Dictionary(recovery.statuses.map { ($0.agentID, $0) }, uniquingKeysWith: { first, _ in first })
        for (key, signatures) in recovery.pendingPermissions {
            guard let row = statuses[key], let scannedRow = scanned[key], row.eventName == "PermissionRequest",
                  scannedRow.eventName == "PermissionRequest",
                  abs(row.updatedAt.timeIntervalSince(scannedRow.updatedAt)) < 0.001 else { continue }
            pending[key, default: []].formUnion(signatures)
        }
        approvals.merge(recovery.approvals)
        dropAnsweredApprovals()
        return changed
    }

    private func discardUnusedSessions(endedAt ends: [String: Date]) -> Bool {
        unusedEnds.merge(ends) { max($0, $1) }
        let keys = ends.filter { key, end in statuses[key].map { $0.updatedAt <= end } ?? false }.keys
        for key in keys {
            statuses[key] = nil
            pending[key] = nil
        }
        return !keys.isEmpty
    }

    /// Uses the absolute age so a row dated in the future (a backward clock jump) is
    /// pruned too.
    public func prune(now: Date) {
        let cutoff = max(config.staleAfter, config.retention)
        func keep(_ date: Date) -> Bool { abs(now.timeIntervalSince(date)) <= cutoff }
        statuses = statuses.filter { keep($0.value.updatedAt) }
        metadataByStatus = metadataByStatus.filter { keep($0.value.lastSeen) }
        metadataBySession = metadataBySession.filter { keep($0.value.lastSeen) }
        pending = pending.filter { statuses[$0.key] != nil }
        backgroundTasks = backgroundTasks.filter { statuses[$0.key] != nil }
        approvals.prune { statuses[$0] != nil }
        internalSessions = internalSessions.filter { keep($0.value) }
        unusedEnds = unusedEnds.filter { keep($0.value) }
        dropAnsweredApprovals()
    }

    public func snapshot(now: Date = Date(), sources: [SourceInfo] = []) -> MonitorSnapshot {
        SnapshotBuilder.build(statuses: Array(statuses.values), config: config, now: now, sources: sources)
    }

    var pendingPermissions: [String: Set<String>] {
        pending
    }

    // MARK: Internal sessions

    var knownInternalSessions: [String: Date] { internalSessions }

    /// Codex marks such a session on whichever event first shows it, so rows it already has are removed too.
    private func dropInternalSession(_ event: HookEvent) -> Bool {
        guard event.provider == "codex", let sessionID = event.sessionID, !sessionID.isEmpty else { return false }
        let known = internalSessions[sessionID]
        guard known != nil || event.raw["internal_session"] == .bool(true) else { return false }
        internalSessions[sessionID] = max(known ?? .distantPast, event.loggedAt)
        if known == nil { discardInternalSessions() }
        return true
    }

    @discardableResult
    private func discardInternalSessions() -> Bool {
        let keys = statuses.filter { $0.value.provider == "codex" && internalSessions[$0.value.sessionID ?? ""] != nil }.keys
        for key in keys {
            statuses[key] = nil
            pending[key] = nil
        }
        return !keys.isEmpty
    }

    // MARK: Acknowledging

    /// Shows a finished session as Idle until its next event; false when the row has changed since `shown` was drawn.
    /// Its finished subagents go with it, or the session would still show as Done.
    @discardableResult
    public func acknowledge(_ shown: AgentStatus, now: Date) -> Bool {
        guard let current = statuses[shown.agentID], current.updatedAt == shown.updatedAt,
              SnapshotBuilder.settledMode(of: current, now: now) == .completed else { return false }
        let sessionID = current.sessionID.flatMap { $0.isEmpty ? nil : $0 }
        for (key, var row) in statuses where SnapshotBuilder.settledMode(of: row, now: now) == .completed
            && (key == shown.agentID || sessionID != nil && row.provider == shown.provider && row.sessionID == sessionID) {
            row.mode = .idleReady
            row.message = nil
            row.acknowledged = true
            statuses[key] = row
        }
        return true
    }

    // MARK: Metadata

    private func relabelRows(after event: HookEvent) -> AgentStatus? {
        guard let title = titleFromEvent(event)?.text, let sessionID = event.sessionID, !sessionID.isEmpty else { return nil }
        var changed: AgentStatus?
        for (key, var row) in statuses where row.provider == event.provider && row.sessionID == sessionID {
            let before = row
            metadataByStatus[key]?.title = title
            relabelWithKnownTitle(&row)
            guard row != before else { continue }
            statuses[key] = row
            changed = row
        }
        return changed
    }

    private func updateMetadata(for event: HookEvent) -> StatusMetadata {
        let title = titleFromEvent(event)
        var sessionMetadata: StatusMetadata?
        if let sessionID = event.sessionID, !sessionID.isEmpty {
            let key = "\(event.provider):session:\(sessionID)"
            var entry = metadataBySession[key] ?? StatusMetadata()
            entry.update(with: event, title: title)
            metadataBySession[key] = entry
            sessionMetadata = entry
        }
        var statusMetadata = metadataByStatus[event.statusKey] ?? StatusMetadata()
        statusMetadata.update(with: event, title: title)
        metadataByStatus[event.statusKey] = statusMetadata

        guard let sessionMetadata else { return statusMetadata }
        return StatusMetadata(cwd: statusMetadata.cwd ?? sessionMetadata.cwd,
                              title: statusMetadata.title ?? sessionMetadata.title,
                              origin: statusMetadata.origin ?? sessionMetadata.origin,
                              lastSeen: statusMetadata.lastSeen)
    }

    private func titleFromEvent(_ event: HookEvent) -> EventTitle? {
        if event.provider == "codex", let sessionID = event.sessionID, let title = codexSessionTitle(sessionID) {
            return EventTitle(text: title, overrides: true)
        }
        if let title = PyText.nonEmptyString(event.raw["session_title"]).map(PyText.strip), !title.isEmpty {
            return EventTitle(text: DisplayNames.truncate(title, DisplayNames.titleLimit), overrides: true)
        }
        guard event.eventName == "UserPromptSubmit" || event.eventName == "PreInvocation",
              let summary = DisplayNames.summarizePrompt(event.raw["prompt"]?.stringValue) else { return nil }
        return EventTitle(text: summary, overrides: false)
    }

    private func codexSessionTitle(_ sessionID: String) -> String? {
        guard !sessionID.isEmpty, let title = codexTitle?(sessionID), !title.isEmpty else { return nil }
        return title
    }

    /// Lets the next live event keep a restored row's label without overwriting
    /// metadata that live events already set.
    private func seedMetadata(from status: AgentStatus) {
        let seed = StatusMetadata(cwd: status.cwd, title: Self.titleFromDisplayName(status),
                                  origin: status.origin, lastSeen: status.updatedAt)
        metadataByStatus[status.agentID, default: StatusMetadata()].fill(from: seed)
        if let sessionID = status.sessionID, !sessionID.isEmpty {
            metadataBySession["\(status.provider):session:\(sessionID)", default: StatusMetadata()].fill(from: seed)
        }
    }

    /// A recovery scan only sees the log's tail, so without this it would relabel
    /// long sessions whose first prompt fell outside that window.
    private func relabelWithKnownTitle(_ status: inout AgentStatus) {
        guard let short = Self.shortLabel(for: status) else { return }
        let own = metadataByStatus[status.agentID]
        let session = status.sessionID.flatMap { $0.isEmpty ? nil : metadataBySession["\(status.provider):session:\($0)"] }
        let indexTitle = status.provider == "codex" ? status.sessionID.flatMap(codexSessionTitle) : nil
        guard let title = indexTitle ?? own?.title ?? session?.title else { return }
        // The row's cwd is its newest event's, which a live event would have
        // recorded before labeling.
        let cwd = status.cwd ?? own?.cwd ?? session?.cwd
        status.displayName = DisplayNames.displayName(project: DisplayNames.projectName(cwd: cwd), title: title,
                                                      short: short, fallback: status.displayName)
    }

    static func shortLabel(for status: AgentStatus) -> String? {
        let agentPrefix = "\(status.provider):agent:"
        if PyText.startsWith(status.agentID, agentPrefix) {
            let agentID = String(decoding: status.agentID.utf8.dropFirst(agentPrefix.utf8.count), as: UTF8.self)
            return "agent " + DisplayNames.shortID(agentID, provider: status.provider)
        }
        guard let sessionID = status.sessionID, !sessionID.isEmpty else { return nil }
        return DisplayNames.shortID(sessionID, provider: status.provider)
    }

    /// Nil without a cwd, because then the project prefix can't be told apart from
    /// the title.
    static func titleFromDisplayName(_ status: AgentStatus) -> String? {
        guard let cwd = status.cwd, let project = DisplayNames.projectName(cwd: cwd),
              let short = shortLabel(for: status) else { return nil }
        let suffix = " (\(short))"
        guard PyText.endsWith(status.displayName, suffix) else { return nil }
        let body = String(decoding: status.displayName.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
        let projectPrefix = "\(project): "
        if PyText.startsWith(body, projectPrefix) {
            let title = String(decoding: body.utf8.dropFirst(projectPrefix.utf8.count), as: UTF8.self)
            return title.isEmpty ? nil : title
        }
        return body.isEmpty || body == project ? nil : body
    }

    // MARK: Status

    private func makeStatus(for event: HookEvent, metadata: StatusMetadata) -> AgentStatus? {
        guard let mode = ModeClassifier.mode(for: event) else { return nil }
        if isCodexHelperEvent(event, metadata: metadata) { return nil }

        let label = DisplayNames.fallbackProviderLabel(event.provider)
        let displayName: String
        if let agentID = event.agentID, !agentID.isEmpty {
            let short = DisplayNames.shortID(agentID, provider: event.provider)
            displayName = self.displayName(for: event, metadata: metadata, short: "agent \(short)",
                                           fallback: "\(label) agent \(short)")
        } else if let sessionID = event.sessionID, !sessionID.isEmpty {
            let short = DisplayNames.shortID(sessionID, provider: event.provider)
            displayName = self.displayName(for: event, metadata: metadata, short: short,
                                           fallback: "\(label) session \(short)")
        } else {
            displayName = label
        }

        // Claude opens a session again after compacting it, which must not make the session look unused.
        let compacted = event.eventName == "SessionStart" && event.raw["source"] == .string("compact")
        return AgentStatus(provider: event.provider, agentID: event.statusKey, displayName: displayName,
                           mode: mode, updatedAt: event.loggedAt, eventName: compacted ? "PostCompact" : event.eventName,
                           sessionID: event.sessionID, cwd: event.cwd, toolName: event.toolName,
                           message: event.message, origin: event.origin ?? metadata.origin)
    }

    private func displayName(for event: HookEvent, metadata: StatusMetadata, short: String, fallback: String) -> String {
        DisplayNames.displayName(project: DisplayNames.projectName(cwd: metadata.cwd ?? event.cwd),
                                 title: metadata.title, short: short, fallback: fallback)
    }

    /// Checking the session's title too drops every later event of a helper session.
    private func isCodexHelperEvent(_ event: HookEvent, metadata: StatusMetadata) -> Bool {
        guard event.provider == "codex" else { return false }
        let parts = [metadata.title,
                     PyText.nonEmptyString(event.raw["prompt"]),
                     PyText.nonEmptyString(event.raw["message"]),
                     PyText.nonEmptyString(event.raw["last_assistant_message"])]
        let text = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ").lowercased()
        guard !text.isEmpty else { return false }
        return PyText.contains(text, anyOf: Self.codexHelperPrompts)
    }

    // MARK: Permissions

    static func permissionSignature(_ event: HookEvent) -> String? {
        guard let toolInput = event.raw["tool_input"]?.objectValue,
              let command = PyText.nonEmptyString(toolInput["command"]) else { return nil }
        let toolName = PyText.nonEmptyString(event.raw["tool_name"]) ?? event.toolName ?? ""
        return "\(toolName)\u{0}\(command)"
    }

    /// Unlike Python, PostToolUseFailure releases a prompt (a denial logs no
    /// PostToolUse*, so the command ran) and SubagentStop clears its subagent's
    /// prompts, since turn-ending events never carry an agent_id.
    private func trackPendingPermissions(_ event: HookEvent) {
        let key = event.statusKey
        let signature = Self.permissionSignature(event)
        approvals.observe(event, signature: signature)
        defer { dropAnsweredApprovals() }
        switch event.eventName {
        case "PermissionRequest" where signature != nil:
            pending[key, default: []].insert(signature!)
        case "PostToolUse", "PostToolUseFailure":
            guard let signature, var set = pending[key] else { return }
            set.remove(signature)
            pending[key] = set.isEmpty ? nil : set
        case "Stop", "Interrupt", "SessionEnd", "SubagentStop", "UserPromptSubmit", "PermissionResolved":
            pending[key] = nil
        default:
            break
        }
    }

    // MARK: Codex approvals

    /// Prompts whose answer has to be looked up, because Codex sends no hook for it.
    public var codexApprovals: [CodexApproval] { approvals.waiting }

    private func dropAnsweredApprovals() {
        guard !approvals.waiting.isEmpty else { return }
        approvals.keepWaiting { pending[$0.statusKey]?.contains($0.signature) ?? false }
    }

    /// The row leaves Ask only once no other prompt of its session is open. It takes the decision's own time, so
    /// events logged between the decision and this call do not count as late.
    @discardableResult
    public func resolve(_ approval: CodexApproval, _ decision: CodexDecision) -> AgentStatus? {
        guard approvals.waiting.contains(approval) else { return nil }
        if !decision.approved { approvals.closeDenied(approval) }
        let key = approval.statusKey
        pending[key]?.remove(approval.signature)
        if pending[key]?.isEmpty ?? false { pending[key] = nil }
        dropAnsweredApprovals()
        guard pending[key] == nil, !approvals.hasUnnamedPrompt(key), var row = statuses[key],
              row.mode == .waitingForInput, row.eventName == "PermissionRequest" else { return nil }
        row.mode = decision.approved ? .toolRunning : .working
        row.eventName = "PermissionResolved"
        row.updatedAt = max(row.updatedAt, decision.decidedAt)
        statuses[key] = row
        return row
    }

    /// Claude sends no SubagentStop for a subagent killed with its session, nor OpenCode or Pi
    /// for one that failed, asked or was killed (they run synchronously, so the parent's turn end closes them), nor
    /// Antigravity for one that was canceled (its parent's Stop says whether anything still runs).
    /// A Claude Stop closes only ids its `background_task_ids` dropped since the last one,
    /// because the list also holds workflow and shell task ids.
    private func completeFinishedSubagents(after event: HookEvent) {
        guard event.agentID?.isEmpty ?? true, let sessionID = event.sessionID, !sessionID.isEmpty else { return }
        let prefix = "\(event.provider):agent:"
        let finished: (String) -> Bool
        let endsEverything = event.provider == "opencode" || event.provider == "pi"
            || event.provider == "antigravity" && event.raw["fully_idle"] != .bool(false)
        if endsEverything, ["Stop", "StopFailure", "Interrupt"].contains(event.eventName) {
            finished = { _ in true }
        } else if event.eventName == "SessionEnd" {
            backgroundTasks[event.statusKey] = nil
            finished = { _ in true }
        } else if event.eventName == "Stop", let ids = event.raw["background_task_ids"]?.arrayValue {
            let running = Set(ids.compactMap(\.stringValue))
            let dropped = Set((backgroundTasks[event.statusKey] ?? []).subtracting(running).map { prefix + $0 })
            backgroundTasks[event.statusKey] = running
            finished = { dropped.contains($0) }
        } else {
            return
        }
        for (key, var row) in statuses where row.mode.isActive && row.sessionID == sessionID
            && PyText.startsWith(key, prefix) && finished(key) {
            row.mode = .completed
            row.updatedAt = event.loggedAt
            row.eventName = event.eventName
            row.toolName = nil
            statuses[key] = row
            pending[key] = nil
        }
    }

    /// `notificationType` must already be stripped and lowercased.
    static func shouldIgnoreTransition(from previous: AgentStatus?, to current: AgentStatus, pending: Set<String>,
                                       notificationType: String? = nil) -> Bool {
        if current.eventName == "Notification" {
            // Claude's idle_prompt Notification (~60 s after Stop) must not turn Done into Ask.
            if previous?.mode == .completed || previous?.acknowledged == true { return true }
            // idle_prompt also follows SessionStart, and a key with no row means a log
            // scan whose tail window began after the Stop.
            if notificationType == "idle_prompt" && (previous == nil || previous?.mode == .idleReady) { return true }
        }
        guard let previous else { return false }
        if holdsQuestion(previous, against: current) { return true }
        // Answering the prompt must not hide a question that came up meanwhile.
        if current.mode == .waitingForInput,
           ModeClassifier.isQuestionTool(provider: current.provider, toolName: current.toolName) { return false }
        // An approval prompt stays up until its command finishes or the turn ends.
        return previous.mode == .waitingForInput && previous.eventName == "PermissionRequest"
            && current.eventName != "PermissionRequest" && !pending.isEmpty
    }

    private static let turnEvents: Set<String> = [
        "UserPromptSubmit", "Stop", "SubagentStop", "Interrupt", "SessionEnd", "SessionStart",
        // Antigravity calls its model again only once the turn's tools have returned.
        "PreInvocation",
    ]

    /// A question stays up while the session's other tools keep running; a Codex row that waits after a Stop is a
    /// plan review.
    private static func holdsQuestion(_ previous: AgentStatus, against current: AgentStatus) -> Bool {
        guard previous.mode == .waitingForInput, ["claude", "codex", "antigravity"].contains(previous.provider),
              ModeClassifier.isQuestionTool(provider: previous.provider, toolName: previous.toolName)
                || previous.provider == "codex" && previous.eventName == "Stop" else { return false }
        return !ModeClassifier.isQuestionTool(provider: current.provider, toolName: current.toolName)
            && !turnEvents.contains(current.eventName) && current.mode != .blockedError
    }
}

/// Codex session-index titles override an existing title, while prompt titles only
/// fill an empty one so the first prompt sticks.
private struct EventTitle {
    var text: String
    var overrides: Bool
}

struct StatusMetadata: Equatable {
    var cwd: String?
    var title: String?
    var origin: String?
    var lastSeen: Date = .distantPast

    fileprivate mutating func update(with event: HookEvent, title: EventTitle?) {
        if let cwd = event.cwd, !cwd.isEmpty { self.cwd = cwd }
        if let title, self.title == nil || title.overrides { self.title = title.text }
        if let origin = event.origin { self.origin = origin }
        lastSeen = max(lastSeen, event.loggedAt)
    }

    mutating func fill(from seed: StatusMetadata) {
        cwd = cwd ?? seed.cwd
        title = title ?? seed.title
        origin = origin ?? seed.origin
        lastSeen = max(lastSeen, seed.lastSeen)
    }
}

public enum SnapshotBuilder {
    static let completedVisible: TimeInterval = 1200
    /// A Working row from PostToolUse settles to Completed after this long.
    static let postToolWorkingVisible: TimeInterval = 120

    public static func build(statuses: [AgentStatus], config: MonitorConfig, now: Date, sources: [SourceInfo]) -> MonitorSnapshot {
        var fresh: [AgentStatus] = []
        var stale: [AgentStatus] = []
        for original in statuses {
            var status = original
            status.mode = settledMode(of: original, now: now)
            status.stale = isStale(status, config: config, now: now)
            if status.stale { stale.append(status) } else { fresh.append(status) }
        }

        if fresh.contains(where: { $0.mode.isActive }) {
            for var status in fresh where !status.mode.isActive {
                status.stale = true
                stale.append(status)
            }
            fresh.removeAll { !$0.mode.isActive }
        }

        fresh.sort(by: displayOrder)
        stale.sort(by: displayOrder)

        let aggregate = AggregateStatus(mode: fresh.first?.mode ?? .idleReady,
                                        activeCount: fresh.filter { $0.mode.isActive }.count,
                                        staleCount: stale.count,
                                        representative: fresh.first)
        return MonitorSnapshot(collectedAt: now, sources: sources, aggregate: aggregate,
                               statuses: fresh, staleStatuses: stale)
    }

    static func settledMode(of status: AgentStatus, now: Date) -> AgentMode {
        let settled = status.mode == .working && status.eventName == "PostToolUse"
            && status.age(now: now) > postToolWorkingVisible
        return settled ? .completed : status.mode
    }

    /// A row dated further ahead than this (a backward clock jump) would otherwise
    /// never age.
    static let futureTolerance: TimeInterval = 300

    static func isStale(_ status: AgentStatus, config: MonitorConfig, now: Date) -> Bool {
        if status.updatedAt.timeIntervalSince(now) > futureTolerance { return true }
        let age = status.age(now: now)
        switch status.mode {
        case .completed: return age > completedVisible
        // An idle row is only news at the moment it arrives.
        case .idleReady: return age > 0
        default: return age > config.staleAfter
        }
    }

    /// agentID breaks ties so the order is deterministic.
    static func displayOrder(_ a: AgentStatus, _ b: AgentStatus) -> Bool {
        if a.mode.priority != b.mode.priority { return a.mode.priority < b.mode.priority }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        return a.agentID < b.agentID
    }
}
