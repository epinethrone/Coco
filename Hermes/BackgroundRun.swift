import Foundation

/// A turn that was running when the reader moved to another chat. Its own
/// connection stays open so the host keeps telling us what it is doing;
/// this is the little the status line needs from those events.
@MainActor
struct BackgroundRun {
    enum Finish: Equatable { case completed, failed, interrupted }

    static let silence: TimeInterval = 180

    var cacheID: String
    var storedKey: String
    var runtimeID: String?
    var activityID: UUID?
    var startedAt: Date?
    var tools: [LiveTool]
    var base: LiveStatus.Base
    var delegation: DelegationLedger
    var waiting = 0
    var finished: Finish?
    var lastEvent: Date

    init(cacheID: String, storedKey: String, runtimeID: String?, activityID: UUID?, startedAt: Date?,
         tools: [LiveTool], base: LiveStatus.Base, delegation: DelegationLedger, now: Date) {
        self.cacheID = cacheID; self.storedKey = storedKey; self.runtimeID = runtimeID
        self.activityID = activityID; self.startedAt = startedAt
        self.tools = tools; self.base = base == .none ? .thinking : base
        self.delegation = delegation; self.lastEvent = now
    }

    mutating func apply(_ event: [String: Any], now: Date) {
        guard let type = event["type"] as? String else { return }
        // Broadcasts of other sessions are not this run's.
        if let session = event["session_id"] as? String, let runtimeID, session != runtimeID { return }
        lastEvent = now
        let payload = event["payload"] as? [String: Any] ?? [:]
        if type.hasPrefix("subagent.") {
            delegation.apply(type, payload: payload, anchor: nil, activity: activityID)
            return
        }
        switch type {
        case "status.update":
            if finished == nil, let runtimeID, event["session_id"] as? String == runtimeID {
                _ = base.applyCompactionStatus(payload)
            }
        case "message.start":
            finished = nil
            _ = base.endCompaction()
        case "tool.start":
            guard let id = ActivityWork.callID(payload) else { return }
            _ = base.endCompaction()
            tools.removeAll { $0.id == id }
            tools.append(HermesChat.liveTool(id: id, name: payload["name"] as? String ?? "", payload: payload))
            waiting = 0
        case "tool.complete":
            let id = ActivityWork.callID(payload) ?? ""
            tools.removeAll { $0.id == id }
            if tools.isEmpty, base != .compacting { base = .thinking }
        case "tool.progress":
            let id = ActivityWork.callID(payload) ?? ""
            if let i = tools.firstIndex(where: { $0.id == id }), let m = payload["message"] as? String, !m.isEmpty {
                tools[i].progress = m
            }
        case "reasoning.delta":
            if base.endCompaction() || tools.isEmpty { base = .thinking }
        case "message.delta":
            if base.endCompaction() || tools.isEmpty { base = .writing }
            waiting = 0
        case "session.info":
            if payload["running"] as? Bool == false { finished = finished ?? .completed }
        case "message.complete":
            _ = base.endCompaction()
            switch payload["status"] as? String ?? "completed" {
            case "failed", "error": finished = .failed
            case "interrupted": finished = .interrupted
            default: break // the run ends when the host says the session stopped
            }
        case "error":
            finished = .failed
        default:
            break
        }
    }

    /// A question went unanswered while the reader was elsewhere.
    mutating func requestArrived(now: Date) { waiting += 1; lastEvent = now }

    func isStale(now: Date) -> Bool { now.timeIntervalSince(lastEvent) > Self.silence }

    var liveChildren: Int { delegation.tasks.filter { $0.state.isLive }.count }

    /// The line this run adds under the avatar, nil once it is over.
    func line() -> String? {
        guard finished == nil else { return nil }
        if waiting > 0 { return "Waiting for your approval" }
        return LiveStatus.line(tools: tools, subagents: liveChildren, base: base, stopping: false, turnActive: true)
    }
}
