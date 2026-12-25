// Combine is imported only for `ObservableObject`/`@Published` (iOS 16 has no `@Observable`);
// no Combine pipelines are used.
import Combine
import Foundation
import SwiftUI
import UIKit

/// Wires all server components together and exposes their state to SwiftUI.
@MainActor
final class AppState: ObservableObject {
    enum ServerStatus: Equatable {
        case stopped
        case starting
        case running
        case failed(String)

        var label: String {
            switch self {
            case .stopped: return "Stopped"
            case .starting: return "Starting…"
            case .running: return "Running"
            case .failed(let message): return "Error: \(message)"
            }
        }
    }

    // MARK: Published state

    @Published private(set) var trafficStatus: ServerStatus = .stopped
    @Published private(set) var managementStatus: ServerStatus = .stopped
    @Published private(set) var tlsStatus: ServerStatus = .stopped
    @Published private(set) var projects: [ProjectSummary] = []
    /// GitHub connections by project name; may include projects without a first deployment.
    @Published private(set) var githubConfigs: [String: GitHubSync.Config] = [:]
    @Published private(set) var accessLog: [AccessLogEntry] = []
    @Published private(set) var functionLog: [FunctionLogLine] = []
    @Published private(set) var metrics = MetricsSnapshot()
    /// Requests per second over the last 40 seconds, oldest first.
    @Published private(set) var requestHistory: [Int] = []
    /// Connections the public servers accept right now, and when the phone is cool.
    @Published private(set) var connectionLimit = 32
    @Published private(set) var connectionMaximum = 32
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var addresses: [String] = []
    @Published private(set) var token: String = ""
    @Published private(set) var pairingCode: (code: String, expires: Date)?
    @Published private(set) var tunnelState: TunnelClient.State = .disabled
    @Published private(set) var tlsSummary: TLSIdentityStore.Summary?
    @Published var settings: ServerSettings
    /// User intent: the server should run whenever the app is in the foreground.
    @Published private(set) var wantsRunning = true

    // MARK: Components

    let root: URL
    let settingsStore: SettingsStore
    let store: DeployStore
    let tokens = TokenStore()
    let pairing = PairingManager()
    let env: EnvStore
    let logs = LogStore()
    let metricsCollector = MetricsCollector()
    let persistentLog: PersistentLog
    let functions: FunctionHost
    let proxy = ReverseProxy()
    let edge: EdgeService
    let management: ManagementAPI
    let github: GitHubSync
    let tunnel: TunnelClient
    let tls = TLSIdentityStore()

    private var trafficServer: HTTPServer?
    private var managementServer: HTTPServer?
    private var tlsServer: HTTPServer?
    private var refreshTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var refreshPending = false
    private let serverRegistry = ServerRegistry()

    static let tlsPort: UInt16 = 8443

    private let readThermalState: () -> ProcessInfo.ThermalState

    init(root: URL = DeployStore.defaultRoot(),
         thermalState readThermalState: @escaping () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState }) {
        self.root = root
        self.readThermalState = readThermalState
        settingsStore = SettingsStore(root: root)
        settings = settingsStore.settings
        store = DeployStore(root: root)
        env = EnvStore(root: root)
        persistentLog = PersistentLog(url: root.appendingPathComponent("logs.sqlite"))
        logs.persistent = persistentLog
        functions = FunctionHost(env: env, logs: logs, settings: settingsStore)
        edge = EdgeService(store: store, settings: settingsStore)
        management = ManagementAPI(store: store, tokens: tokens, pairing: pairing, env: env,
                                   logs: logs, metrics: metricsCollector, settings: settingsStore)
        github = GitHubSync(store: store, root: root)
        let edge = self.edge
        tunnel = TunnelClient(root: root) { request in await edge.handle(request) }

        // Function and proxy dispatch.
        let functions = self.functions
        let proxy = self.proxy
        edge.setFunctionHandler { request, deployment, match in
            await functions.handle(request, deployment: deployment, match: match)
        }
        edge.setProxyHandler { request, deployment, match in
            await proxy.handle(request, deployment: deployment, match: match)
        }

        management.github = github
        management.persistent = persistentLog
        management.tunnel = tunnel
        management.onEnvChange = { project in functions.invalidate(project: project) }
        github.onDeploy = { project in functions.invalidate(project: project) }
        let registry = serverRegistry
        management.activeConnections = { await registry.connectionCount() }

        store.onChange = { [weak self] in Task { @MainActor [weak self] in self?.scheduleRefresh() } }
        github.onChange = { [weak self] in Task { @MainActor [weak self] in self?.scheduleRefresh() } }
        logs.onAppend = { [weak self] in Task { @MainActor [weak self] in self?.scheduleRefresh() } }
        tunnel.onStateChange = { [weak self] state in Task { @MainActor [weak self] in self?.tunnelState = state } }

        token = tokens.token
        tlsSummary = tls.summary
        observeSystem()
        refresh()
    }

    // MARK: - Lifecycle

    func start() {
        wantsRunning = true
        startServers()
    }

    func stop() {
        wantsRunning = false
        stopServers()
    }

    /// Called from the scene phase: iOS suspends background apps, so stop cleanly and resume later.
    func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if wantsRunning { startServers() }
        case .background:
            stopServers()
        default:
            break
        }
    }

    private func startServers() {
        guard trafficServer == nil else { return }
        let settings = settingsStore.settings
        let logs = self.logs
        let metrics = metricsCollector
        let onAccess: @Sendable (AccessLogEntry) -> Void = { entry in
            logs.record(entry)
            metrics.record(entry)
        }

        let edge = self.edge
        var trafficConfig = ServerConfiguration(port: settings.trafficPort)
        trafficConfig.limits.maxBodyBytes = 10 * 1024 * 1024
        let traffic = HTTPServer(configuration: trafficConfig) { request in await edge.handle(request) }
        traffic.onAccess = onAccess
        traffic.onStateChange = { [weak self] state in Task { @MainActor [weak self] in self?.trafficStatus = Self.status(state) } }

        let management = self.management
        var managementConfig = ServerConfiguration(port: settings.managementPort)
        managementConfig.limits.maxBodyBytes = 50 * 1024 * 1024
        managementConfig.maxConnections = 8
        managementConfig.headerTimeout = 30
        managementConfig.idleTimeout = 30
        if settings.advertiseBonjour {
            managementConfig.bonjourType = "_pocket._tcp"
            managementConfig.bonjourName = UIDevice.current.name
        }
        let managementServer = HTTPServer(configuration: managementConfig) { request in await management.handle(request) }
        managementServer.onAccess = { entry in logs.record(entry) }
        managementServer.onStateChange = { [weak self] state in Task { @MainActor [weak self] in self?.managementStatus = Self.status(state) } }

        trafficServer = traffic
        self.managementServer = managementServer
        traffic.start()
        managementServer.start()

        if let identity = tls.identity {
            var tlsConfig = trafficConfig
            tlsConfig.port = Self.tlsPort
            tlsConfig.tlsIdentity = identity
            let tlsServer = HTTPServer(configuration: tlsConfig) { request in
                var request = request
                request.headers["X-Forwarded-Proto"] = "https"
                return await edge.handle(request)
            }
            tlsServer.onAccess = onAccess
            tlsServer.onStateChange = { [weak self] state in Task { @MainActor [weak self] in self?.tlsStatus = Self.status(state) } }
            self.tlsServer = tlsServer
            tlsServer.start()
        }

        serverRegistry.set([traffic, tlsServer].compactMap { $0 })
        applyThermalPolicy()
        github.startPolling()
        tunnel.start()
        UIApplication.shared.isIdleTimerDisabled = settings.keepAwake
        startRefreshLoop()
        addresses = NetworkInfo.localAddresses()
    }

    private func stopServers() {
        trafficServer?.stop()
        managementServer?.stop()
        tlsServer?.stop()
        trafficServer = nil
        managementServer = nil
        tlsServer = nil
        serverRegistry.set([])
        github.stopPolling()
        tunnel.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        refreshTask?.cancel()
        refreshTask = nil
        trafficStatus = .stopped
        managementStatus = .stopped
        tlsStatus = .stopped
    }

    private static func status(_ state: HTTPServer.State) -> ServerStatus {
        switch state {
        case .stopped: return .stopped
        case .starting: return .starting
        case .ready: return .running
        case .failed(let message): return .failed(message)
        }
    }

    // MARK: - Actions

    func regenerateToken() {
        token = tokens.regenerate()
    }

    func newPairingCode() {
        pairingCode = pairing.newCode()
    }

    func rollback(project: String, to id: String? = nil) throws {
        try store.rollback(project: project, to: id)
        functions.invalidate(project: project)
    }

    func deleteProject(_ project: String) throws {
        try store.deleteProject(project)
        env.removeAll(project: project)
        github.remove(project: project)
        functions.invalidate(project: project)
    }

    func updateSettings(_ change: (inout ServerSettings) -> Void) {
        let before = settingsStore.settings
        settingsStore.update(change)
        settings = settingsStore.settings
        UIApplication.shared.isIdleTimerDisabled = trafficServer != nil && settings.keepAwake
        if before.blockPrivateNetworkFetch != settings.blockPrivateNetworkFetch {
            functions.invalidate(project: "*")
        }
        // Port or Bonjour changes require a listener restart.
        if before.trafficPort != settings.trafficPort || before.managementPort != settings.managementPort
            || before.advertiseBonjour != settings.advertiseBonjour, trafficServer != nil {
            stopServers()
            startServers()
        }
    }

    func importTLS(_ data: Data, password: String) throws {
        let summary = try tls.importPKCS12(data, password: password)
        tlsSummary = summary
        restartIfRunning()
    }

    func removeTLS() {
        tls.remove()
        tlsSummary = nil
        restartIfRunning()
    }

    func configureTunnel(url: String, secret: String?, enabled: Bool) {
        tunnel.configure(url: url, secret: secret, enabled: enabled && trafficServer != nil)
    }

    func clearLogs() {
        persistentLog.clear()
        metricsCollector.reset()
        refresh()
    }

    private func restartIfRunning() {
        guard trafficServer != nil else { return }
        stopServers()
        startServers()
    }

    // MARK: - Refresh

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            refreshPending = false
            refresh()
        }
    }

    func refresh() {
        projects = store.projects()
        githubConfigs = github.allConfigs()
        accessLog = logs.recentAccess(limit: 100)
        functionLog = logs.functionLines(project: nil, limit: 200)
        syncPairingCode()
    }

    /// Drops the displayed code once it expired, was used, or was locked after wrong attempts.
    private func syncPairingCode() {
        if pairingCode != nil, pairing.current() == nil { pairingCode = nil }
    }

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let count = await self.connectionCount()
                self.metrics = self.metricsCollector.snapshot(activeConnections: count)
                self.requestHistory = self.metricsCollector.requestHistory()
                self.syncPairingCode()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private func connectionCount() async -> Int {
        await serverRegistry.connectionCount()
    }

    // MARK: - System events

    private func observeSystem() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applyThermalPolicy() }
        })
        observers.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Drop warm function instances and cached modules; they are recreated on demand.
                self.functions.trim()
                self.logs.log(project: "system", level: "warn", "Memory warning: released function instances")
            }
        })
    }

    /// Thermal protection: fewer connections when hot, refuse new ones when critical.
    private func applyThermalPolicy() {
        thermalState = readThermalState()
        let servers = [trafficServer, tlsServer].compactMap { $0 }
        if !servers.isEmpty {
            connectionMaximum = servers.map(\.configuration.maxConnections).reduce(0, +)
            switch thermalState {
            case .serious: connectionLimit = servers.map { $0.configuration.maxConnections / 4 }.reduce(0, +)
            case .critical: connectionLimit = 0
            default: connectionLimit = connectionMaximum
            }
        }
        for server in servers {
            let max = server.configuration.maxConnections
            switch thermalState {
            case .nominal, .fair:
                server.setAdmission(limit: max, rejectAll: false)
            case .serious:
                server.setAdmission(limit: max / 4, rejectAll: false)
            case .critical:
                server.setAdmission(limit: 1, rejectAll: true)
            @unknown default:
                server.setAdmission(limit: max, rejectAll: false)
            }
        }
        if thermalState == .critical {
            logs.log(project: "system", level: "warn", "Thermal state critical: rejecting new connections")
        }
    }
}

/// Thread-safe list of public-facing servers, used to count connections off the main actor.
nonisolated final class ServerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var servers: [HTTPServer] = []

    func set(_ servers: [HTTPServer]) {
        lock.withLock { self.servers = servers }
    }

    func connectionCount() async -> Int {
        var total = 0
        for server in lock.withLock({ servers }) {
            total += await server.activeConnectionCount()
        }
        return total
    }
}

/// Local IP addresses for display (Wi-Fi and wired interfaces).
nonisolated enum NetworkInfo {
    static func localAddresses() -> [String] {
        var result: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = cursor {
            defer { cursor = interface.pointee.ifa_next }
            let name = String(cString: interface.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge"),
                  let address = interface.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
