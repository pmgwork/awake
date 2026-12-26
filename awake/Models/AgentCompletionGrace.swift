import Foundation

/// Tracks the transition from running agents to no agents without extending
/// the deadline on subsequent heartbeat ticks. A new run cancels the grace.
struct AgentCompletionGrace {
    private var lastRunning: Set<AgentProvider> = []
    private var finishedAt: Date?

    mutating func retainProviders(_ enabled: Set<AgentProvider>) {
        lastRunning.formIntersection(enabled)
        if lastRunning.isEmpty { finishedAt = nil }
    }

    mutating func update(running: Set<AgentProvider>, duration: TimeInterval, now: Date) -> Date? {
        if !running.isEmpty {
            lastRunning = running
            finishedAt = nil
            return nil
        }
        if !lastRunning.isEmpty && finishedAt == nil {
            finishedAt = now
        }
        guard let finishedAt, duration.isFinite, duration > 0 else { return nil }
        return finishedAt.addingTimeInterval(duration)
    }
}
