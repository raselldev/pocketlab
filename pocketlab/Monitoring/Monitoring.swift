import Foundation

/// Fixed-capacity ring buffer.
nonisolated struct RingBuffer<Element> {
    private var storage: [Element] = []
    private var head = 0
    let capacity: Int

    init(capacity: Int) { self.capacity = max(1, capacity) }

    mutating func append(_ element: Element) {
        if storage.count < capacity {
            storage.append(element)
        } else {
            storage[head] = element
            head = (head + 1) % capacity
        }
    }

    /// Oldest first.
    var elements: [Element] {
        Array(storage[head...] + storage[..<head])
    }

    mutating func removeAll() {
        storage.removeAll()
        head = 0
    }
}

/// One line written by a function (`console.log`, runtime errors, etc.).
nonisolated struct FunctionLogLine: Codable, Sendable, Identifiable {
    var id: UInt64
    var date: Date
    var project: String
    var level: String
    var message: String
}

/// In-memory logs: access log plus per-project function output.
nonisolated final class LogStore: @unchecked Sendable {
    private let lock = NSLock()
    private var access = RingBuffer<AccessLogEntry>(capacity: 500)
    private var functionLogs: [String: RingBuffer<FunctionLogLine>] = [:]
    private var sequence: UInt64 = 0

    /// Notifies observers (UI) that something was appended.
    var onAppend: (@Sendable () -> Void)?
    /// Optional on-disk copy of everything logged.
    var persistent: PersistentLog?

    func record(_ entry: AccessLogEntry) {
        lock.withLock { access.append(entry) }
        persistent?.record(entry)
        onAppend?()
    }

    func recentAccess(limit: Int = 100) -> [AccessLogEntry] {
        lock.withLock { Array(access.elements.suffix(limit)) }
    }

    func log(project: String, level: String, _ message: String) {
        let trimmed = message.count > 4_000 ? String(message.prefix(4_000)) + "…" : message
        let line: FunctionLogLine = lock.withLock {
            sequence += 1
            let line = FunctionLogLine(id: sequence, date: Date(), project: project, level: level, message: trimmed)
            var buffer = functionLogs[project] ?? RingBuffer(capacity: 500)
            buffer.append(line)
            functionLogs[project] = buffer
            return line
        }
        persistent?.record(line)
        onAppend?()
    }

    /// Function log lines with `id > after`, optionally filtered by project.
    func functionLines(project: String?, after: UInt64 = 0, limit: Int = 200) -> [FunctionLogLine] {
        lock.withLock {
            let source: [FunctionLogLine]
            if let project {
                source = functionLogs[project]?.elements ?? []
            } else {
                source = functionLogs.values.flatMap(\.elements).sorted { $0.id < $1.id }
            }
            return Array(source.filter { $0.id > after }.suffix(limit))
        }
    }

    func clearFunctionLogs(project: String) {
        lock.withLock { _ = functionLogs.removeValue(forKey: project) }
    }
}

/// Aggregated traffic metrics since the server started.
nonisolated struct MetricsSnapshot: Codable, Sendable, Equatable {
    var uptimeSeconds: Double = 0
    var totalRequests: Int = 0
    var requestsPerSecond: Double = 0
    var averageLatencyMs: Double = 0
    var p95LatencyMs: Double = 0
    var bytesSent: UInt64 = 0
    var status2xx: Int = 0
    var status3xx: Int = 0
    var status4xx: Int = 0
    var status5xx: Int = 0
    var activeConnections: Int = 0
    var memoryFootprintMB: Double = 0
    var thermalState: String = "nominal"
}

nonisolated final class MetricsCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var started = Date()
    private var total = 0
    private var bytes: UInt64 = 0
    private var buckets = [0, 0, 0, 0]
    private var latencies = RingBuffer<Double>(capacity: 1_000)
    /// Request counts keyed by whole second, for the request rate and the dashboard chart.
    private var perSecond: [Int: Int] = [:]
    private static let historySeconds = 120

    func record(_ entry: AccessLogEntry) {
        lock.withLock {
            total += 1
            bytes += entry.bytes
            switch entry.status {
            case 200..<300: buckets[0] += 1
            case 300..<400: buckets[1] += 1
            case 400..<500: buckets[2] += 1
            default: buckets[3] += 1
            }
            latencies.append(entry.durationMs)
            let second = Int(entry.date.timeIntervalSince1970.rounded(.down))
            perSecond[second, default: 0] += 1
            if perSecond.count > Self.historySeconds {
                perSecond = perSecond.filter { $0.key > second - Self.historySeconds }
            }
        }
    }

    func reset() {
        lock.withLock {
            started = Date()
            total = 0
            bytes = 0
            buckets = [0, 0, 0, 0]
            latencies.removeAll()
            perSecond.removeAll()
        }
    }

    /// Requests in each of the last `seconds` complete seconds, oldest first.
    func requestHistory(seconds: Int = 40, now: Date = Date()) -> [Int] {
        lock.withLock {
            let last = Int(now.timeIntervalSince1970.rounded(.down)) - 1
            return (0..<seconds).map { perSecond[last - (seconds - 1 - $0)] ?? 0 }
        }
    }

    func snapshot(activeConnections: Int, now: Date = Date()) -> MetricsSnapshot {
        // Average over the last 10 complete seconds.
        let rate = Double(requestHistory(seconds: 10, now: now).reduce(0, +)) / 10
        return lock.withLock {
            let values = latencies.elements.sorted()
            var snapshot = MetricsSnapshot()
            snapshot.uptimeSeconds = now.timeIntervalSince(started)
            snapshot.totalRequests = total
            snapshot.requestsPerSecond = rate
            snapshot.averageLatencyMs = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
            snapshot.p95LatencyMs = values.isEmpty ? 0 : values[min(values.count - 1, Int(Double(values.count) * 0.95))]
            snapshot.bytesSent = bytes
            snapshot.status2xx = buckets[0]
            snapshot.status3xx = buckets[1]
            snapshot.status4xx = buckets[2]
            snapshot.status5xx = buckets[3]
            snapshot.activeConnections = activeConnections
            snapshot.memoryFootprintMB = Self.memoryFootprintMB()
            snapshot.thermalState = ThermalMonitor.name(ProcessInfo.processInfo.thermalState)
            return snapshot
        }
    }

    /// Physical memory footprint of this process (what jetsam measures).
    static func memoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / 1_048_576
    }
}

nonisolated enum ThermalMonitor {
    static func name(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
