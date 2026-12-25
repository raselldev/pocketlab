import Foundation

/// Owns warm function instances (one per project) and routes requests into them.
nonisolated final class FunctionHost: @unchecked Sendable {
    private let env: EnvStore
    private let logs: LogStore
    private let settings: SettingsStore
    private let limits: FunctionLimits
    private let wasm: WasmHost

    private let lock = NSLock()
    private var workers: [String: JSWorker] = [:]
    /// In-flight worker creation, so concurrent cold requests share one load.
    private var loading: [String: Task<JSWorker, Error>] = [:]

    init(env: EnvStore, logs: LogStore, settings: SettingsStore, limits: FunctionLimits = FunctionLimits()) {
        self.env = env
        self.logs = logs
        self.settings = settings
        self.limits = limits
        self.wasm = WasmHost(env: env, logs: logs, settings: settings, limits: limits)
    }

    var activeInstanceCount: Int { lock.withLock { workers.count } }

    func handle(_ request: HTTPRequest, deployment: ActiveDeployment, match: Router.Match) async -> HTTPResponse {
        guard let functions = deployment.manifest.functions else { return .error(404) }
        let project = deployment.info.project
        let host = request.headers["Host"] ?? "localhost"
        let query = request.queryString.isEmpty ? "" : "?" + request.queryString
        let url = "http://\(host)\(match.path)\(query)"

        switch functions.runtime {
        case .wasm:
            return await wasm.handle(request, deployment: deployment, url: url, path: match.path)
        case .js:
            do {
                let worker = try await worker(for: deployment)
                let headers = request.headers.map { [$0.name.lowercased(), $0.value] }
                let response = await worker.handle(method: request.method, url: url, headers: headers, body: request.body)
                if worker.isPoisoned { discard(project: project, worker: worker) }
                return response
            } catch {
                logs.log(project: project, level: "error", String(describing: error))
                return .json(500, ["error": "Function failed to load", "message": String(describing: error)])
            }
        }
    }

    /// Drops warm instances for `project` (or all when `"*"`), e.g. after a deploy or env change.
    func invalidate(project: String) {
        let removed: [JSWorker] = lock.withLock {
            if project == "*" {
                defer { workers.removeAll() }
                return Array(workers.values)
            }
            return workers.removeValue(forKey: project).map { [$0] } ?? []
        }
        removed.forEach { $0.dispose() }
        wasm.invalidate(project: project)
    }

    /// Frees all warm instances (memory pressure).
    func trim() {
        invalidate(project: "*")
    }

    // MARK: - Private

    private func worker(for deployment: ActiveDeployment) async throws -> JSWorker {
        let project = deployment.info.project
        let key = deployment.info.id
        let existing: JSWorker? = lock.withLock { workers[project] }
        if let existing, existing.key == key, !existing.isPoisoned { return existing }
        if let existing { discard(project: project, worker: existing) }

        let task: Task<JSWorker, Error> = lock.withLock {
            if let inFlight = loading["\(project)@\(key)"] { return inFlight }
            let entry = deployment.root.appendingPathComponent(deployment.manifest.functions?.entry ?? "index.js")
            let environment = env.environment(project: project)
            let logs = self.logs
            let limits = self.limits
            let block = settings.settings.blockPrivateNetworkFetch
            let task = Task<JSWorker, Error> {
                guard let source = try? String(contentsOf: entry, encoding: .utf8) else {
                    throw JSWorker.LoadError.unreadable(entry.lastPathComponent)
                }
                return try await JSWorker.make(project: project, key: key, source: source, env: environment,
                                               logs: logs, limits: limits, blockPrivateNetwork: block)
            }
            loading["\(project)@\(key)"] = task
            return task
        }
        defer { _ = lock.withLock { loading.removeValue(forKey: "\(project)@\(key)") } }
        let worker = try await task.value
        lock.withLock { workers[project] = worker }
        logs.log(project: project, level: "info", "Function instance started (\(key))")
        return worker
    }

    private func discard(project: String, worker: JSWorker) {
        lock.withLock {
            if workers[project] === worker { workers.removeValue(forKey: project) }
        }
        worker.dispose()
    }
}
