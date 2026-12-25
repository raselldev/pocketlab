import Foundation

/// Short-lived 6-digit pairing code shown in the app, exchanged by the CLI for the API token.
nonisolated final class PairingManager: @unchecked Sendable {
    private let lock = NSLock()
    private var code: String?
    private var expires = Date.distantPast
    private var failures = 0
    private let lifetime: TimeInterval = 300

    /// Creates a new code valid for 5 minutes.
    func newCode() -> (code: String, expires: Date) {
        lock.withLock {
            let value = String(format: "%06d", Int.random(in: 0...999_999))
            code = value
            expires = Date().addingTimeInterval(lifetime)
            failures = 0
            return (value, expires)
        }
    }

    func current() -> (code: String, expires: Date)? {
        lock.withLock {
            guard let code, expires > Date() else { return nil }
            return (code, expires)
        }
    }

    /// Single-use; invalidated after 5 wrong attempts.
    func redeem(_ presented: String) -> Bool {
        lock.withLock {
            guard let code, expires > Date() else { return false }
            if TokenStore.constantTimeEquals(presented, code) {
                self.code = nil
                return true
            }
            failures += 1
            if failures >= 5 { self.code = nil }
            return false
        }
    }
}

/// Authenticated API on the management port.
///
/// | Method | Path | |
/// |---|---|---|
/// | GET | /health | no auth |
/// | POST | /pair | `{"code":"123456"}` → `{"token":…}`, no auth |
/// | POST | /deploy?name=&label= | zip body |
/// | GET | /deployments | all projects |
/// | POST | /rollback?name=[&to=] | |
/// | DELETE | /deployments/<project>/<id> | |
/// | DELETE | /projects/<project> | |
/// | GET/PUT | /projects/<project>/env | |
/// | GET | /logs?name=&after= | function logs |
/// | GET | /access?limit= | access log |
/// | GET | /metrics | |
/// | GET/PUT | /settings | |
/// | GET/PUT/DELETE | /projects/<project>/github, POST …/github/sync | GitHub release sync |
nonisolated final class ManagementAPI: @unchecked Sendable {
    let store: DeployStore
    let tokens: TokenStore
    let pairing: PairingManager
    let env: EnvStore
    let logs: LogStore
    let metrics: MetricsCollector
    let settings: SettingsStore
    var activeConnections: @Sendable () async -> Int = { 0 }
    /// Called after env vars change so warm function instances can be recycled.
    var onEnvChange: (@Sendable (String) -> Void)?
    var github: GitHubSync?
    var persistent: PersistentLog?
    var tunnel: TunnelClient?

    init(store: DeployStore, tokens: TokenStore, pairing: PairingManager, env: EnvStore,
         logs: LogStore, metrics: MetricsCollector, settings: SettingsStore) {
        self.store = store
        self.tokens = tokens
        self.pairing = pairing
        self.env = env
        self.logs = logs
        self.metrics = metrics
        self.settings = settings
    }

    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let segments = request.path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        let method = request.method
        let query = request.query

        // Unauthenticated endpoints.
        if segments == ["health"] && method == "GET" {
            return .json(200, ["status": "ok", "server": "PocketServer"])
        }
        if segments == ["pair"] && method == "POST" {
            struct Body: Decodable { var code: String }
            guard let body = try? JSONDecoder().decode(Body.self, from: request.body) else {
                return .error(400, "Expected {\"code\":\"123456\"}")
            }
            guard pairing.redeem(body.code) else { return .error(403, "Invalid or expired pairing code") }
            return .json(200, ["token": tokens.token])
        }

        guard tokens.authorize(request.headers["Authorization"]) else {
            var response = HTTPResponse.error(401, "Missing or invalid bearer token")
            response.headers["WWW-Authenticate"] = "Bearer"
            return response
        }

        do {
            switch (method, segments) {
            case ("POST", ["deploy"]):
                guard let name = query["name"] else { return .error(400, "Missing ?name=") }
                guard !request.body.isEmpty else { return .error(400, "Empty body; send a zip file") }
                let info = try store.deploy(project: name, zip: request.body, label: query["label"])
                onEnvChange?(name)
                return .json(201, info)

            case ("GET", ["deployments"]), ("GET", ["projects"]):
                return .json(200, store.projects())

            case ("POST", ["rollback"]):
                guard let name = query["name"] else { return .error(400, "Missing ?name=") }
                let info = try store.rollback(project: name, to: query["to"])
                onEnvChange?(name)
                return .json(200, info)

            case ("DELETE", let s) where s.count == 3 && s[0] == "deployments":
                try store.deleteDeployment(project: s[1], id: s[2])
                return HTTPResponse(status: 204)

            case ("DELETE", let s) where s.count == 2 && s[0] == "projects":
                try store.deleteProject(s[1])
                env.removeAll(project: s[1])
                github?.remove(project: s[1])
                onEnvChange?(s[1])
                return HTTPResponse(status: 204)

            case ("GET", let s) where s.count == 3 && s[0] == "projects" && s[2] == "env":
                return .json(200, env.listing(project: s[1]))

            case ("PUT", let s) where s.count == 3 && s[0] == "projects" && s[2] == "env":
                guard DeployStore.isValidProjectName(s[1]) else { return .error(400, "Invalid project name") }
                let update = try JSONDecoder().decode(EnvStore.Update.self, from: request.body)
                try env.apply(update, project: s[1])
                onEnvChange?(s[1])
                return .json(200, env.listing(project: s[1]))

            case ("GET", ["logs"]):
                let after = UInt64(query["after"] ?? "") ?? 0
                let limit = min(Int(query["limit"] ?? "") ?? 200, 500)
                return .json(200, logs.functionLines(project: query["name"], after: after, limit: limit))

            case ("GET", ["access"]):
                if query["persisted"] == "1", let persistent {
                    let limit = min(Int(query["limit"] ?? "") ?? 1000, 10_000)
                    return .json(200, persistent.access(limit: limit))
                }
                let limit = min(Int(query["limit"] ?? "") ?? 100, 500)
                return .json(200, logs.recentAccess(limit: limit))

            case ("GET", ["logs", "export"]):
                guard let persistent else { return .error(501, "Persistent logs are disabled") }
                var response = HTTPResponse(status: 200, contentType: "application/x-ndjson", body: persistent.exportNDJSON())
                response.headers["Content-Disposition"] = "attachment; filename=\"pocket-logs.ndjson\""
                return response

            case ("GET", ["tunnel"]):
                guard let tunnel else { return .error(501, "Tunnel is not available") }
                return .json(200, TunnelStatus(config: tunnel.currentConfig, hasSecret: tunnel.hasSecret))

            case ("PUT", ["tunnel"]):
                guard let tunnel else { return .error(501, "Tunnel is not available") }
                struct Body: Decodable { var url: String; var secret: String?; var enabled: Bool? }
                let body = try JSONDecoder().decode(Body.self, from: request.body)
                tunnel.configure(url: body.url, secret: body.secret, enabled: body.enabled ?? true)
                return .json(200, TunnelStatus(config: tunnel.currentConfig, hasSecret: tunnel.hasSecret))

            case ("GET", ["config", "export"]):
                return .json(200, exportConfig())

            case ("POST", ["config", "import"]):
                let bundle = try JSONDecoder().decode(ConfigBundle.self, from: request.body)
                try importConfig(bundle)
                onEnvChange?("*")
                return .json(200, ["status": "imported"])

            case ("GET", ["metrics"]):
                return .json(200, metrics.snapshot(activeConnections: await activeConnections()))

            case ("GET", ["settings"]):
                return .json(200, settings.settings)

            case ("PUT", ["settings"]):
                struct Patch: Decodable {
                    /// Empty string clears the default project.
                    var defaultProject: String?
                    var blockPrivateNetworkFetch: Bool?
                }
                let patch = try JSONDecoder().decode(Patch.self, from: request.body)
                settings.update { s in
                    if let value = patch.defaultProject { s.defaultProject = value.isEmpty ? nil : value }
                    if let value = patch.blockPrivateNetworkFetch { s.blockPrivateNetworkFetch = value }
                }
                onEnvChange?("*")
                return .json(200, settings.settings)

            case (_, let s) where s.count >= 3 && s[0] == "projects" && s[2] == "github":
                guard let github else { return .error(501, "GitHub sync is not available") }
                return await github.handleAPI(method: method, project: s[1], action: s.count > 3 ? s[3] : nil, body: request.body)

            default:
                return .error(404, "Unknown management endpoint")
            }
        } catch let error as DeployStore.StoreError {
            switch error {
            case .notFound: return .error(404, error.description)
            case .conflict: return .error(409, error.description)
            case .invalidName: return .error(400, error.description)
            }
        } catch let error as ZipExtractor.ZipError {
            return .error(422, error.description)
        } catch let error as Manifest.ValidationError {
            return .error(422, error.description)
        } catch let error as DecodingError {
            return .error(400, "Invalid JSON: \(error)")
        } catch {
            return .error(500, error.localizedDescription)
        }
    }
}

// MARK: - Config export / import

nonisolated struct TunnelStatus: Codable, Sendable {
    var config: TunnelClient.Config?
    var hasSecret: Bool
}

/// Portable configuration (no secrets, no deployment files).
nonisolated struct ConfigBundle: Codable, Sendable {
    var version = 1
    var settings: ServerSettings
    /// project → plain env vars. Secret names are listed so they can be re-entered.
    var env: [String: [String: String]]
    var secretNames: [String: [String]]
    var github: [String: GitHubSync.Config]
    var tunnelURL: String?
}

nonisolated extension ManagementAPI {
    func exportConfig() -> ConfigBundle {
        var env: [String: [String: String]] = [:]
        var secrets: [String: [String]] = [:]
        var github: [String: GitHubSync.Config] = [:]
        for project in store.projects().map(\.name) {
            let listing = self.env.listing(project: project)
            if !listing.vars.isEmpty { env[project] = listing.vars }
            if !listing.secrets.isEmpty { secrets[project] = listing.secrets }
            if var config = self.github?.config(for: project) {
                config.lastAssetID = nil
                config.lastCheck = nil
                config.lastError = nil
                github[project] = config
            }
        }
        return ConfigBundle(settings: settings.settings, env: env, secretNames: secrets, github: github,
                            tunnelURL: tunnel?.currentConfig?.url)
    }

    func importConfig(_ bundle: ConfigBundle) throws {
        let imported = bundle.settings
        settings.update { s in
            s.defaultProject = imported.defaultProject
            s.blockPrivateNetworkFetch = imported.blockPrivateNetworkFetch
            s.keepAwake = imported.keepAwake
            s.advertiseBonjour = imported.advertiseBonjour
        }
        for (project, vars) in bundle.env where DeployStore.isValidProjectName(project) {
            try env.apply(EnvStore.Update(vars: vars, secrets: nil, remove: nil), project: project)
        }
        for (project, config) in bundle.github where DeployStore.isValidProjectName(project) {
            github?.setConfig(config, token: nil, project: project)
        }
        if let url = bundle.tunnelURL, let tunnel, tunnel.currentConfig?.url != url {
            tunnel.configure(url: url, secret: nil, enabled: false)
        }
    }
}
