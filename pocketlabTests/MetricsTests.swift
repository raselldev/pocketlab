import Foundation
import Testing
@testable import pocketlab

struct MetricsTests {
    private func entry(at time: TimeInterval) -> AccessLogEntry {
        AccessLogEntry(date: Date(timeIntervalSince1970: time), port: 8080, remote: "10.0.0.2", method: "GET",
                       host: "", path: "/", status: 200, bytes: 1, durationMs: 1)
    }

    @Test func historyCountsCompleteSecondsOldestFirst() {
        let metrics = MetricsCollector()
        for time in [1_000.1, 1_000.9, 1_002.5, 1_003.2] { metrics.record(entry(at: time)) }
        // 1003 is still in progress, so the window is 1000, 1001, 1002.
        #expect(metrics.requestHistory(seconds: 3, now: Date(timeIntervalSince1970: 1_003.9)) == [2, 0, 1])
    }

    @Test func historyKeepsRecentSecondsAfterPruning() {
        let metrics = MetricsCollector()
        for second in 0..<500 { metrics.record(entry(at: 1_000 + Double(second))) }
        #expect(metrics.requestHistory(seconds: 40, now: Date(timeIntervalSince1970: 1_500)) == Array(repeating: 1, count: 40))
        metrics.reset()
        #expect(metrics.requestHistory(seconds: 2, now: Date(timeIntervalSince1970: 1_500)) == [0, 0])
    }

    @Test func rateIsNotCappedUnderHeavyLoad() {
        let metrics = MetricsCollector()
        for index in 0..<30_000 { metrics.record(entry(at: 1_000 + Double(index) / 3_000)) }
        let snapshot = metrics.snapshot(activeConnections: 0, now: Date(timeIntervalSince1970: 1_010.5))
        #expect(snapshot.requestsPerSecond == 3_000)
    }

    @MainActor @Test func serverConditionFollowsIntentThenListenerThenHeat() {
        #expect(ServerCondition(wantsRunning: false, traffic: .running, thermal: .critical) == .stopped)
        #expect(ServerCondition(wantsRunning: true, traffic: .failed("in use"), thermal: .nominal) == .failed("in use"))
        #expect(ServerCondition(wantsRunning: true, traffic: .stopped, thermal: .nominal) == .starting)
        #expect(ServerCondition(wantsRunning: true, traffic: .running, thermal: .fair) == .running)
        #expect(ServerCondition(wantsRunning: true, traffic: .running, thermal: .serious) == .hot)
        #expect(ServerCondition(wantsRunning: true, traffic: .running, thermal: .critical) == .critical)
    }
}
