import Foundation
import os

/// Pulls deployment zips from GitHub Releases. The iPhone only makes outbound requests,
/// so this works behind NAT without exposing the device.
///
/// Expected CI output: a release whose assets include `pocket.zip` (configurable).
nonisolated final class GitHubSync: @unchecked Sendable {
    nonisolated struct Config: Codable, Equatable, Sendable {
        /// `owner/repo`
        var repo: String
        var asset: String = "pocket.zip"
        /// Auto-sync interval in minutes; 0 disables polling.
        var intervalMinutes: Int = 0
        var lastAssetID: Int?
        var lastTag: String?
        var lastCheck: Date?
        var lastError: String?
    }

    nonisolated struct PublicConfig: Codable, Sendable {
        var config: Config
        var hasToken: Bool
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            var id: Int
            var name: String
            var url: String
            var size: Int
        }
        var tag_name: String
        var assets: [Asset]
    }

    enum SyncResult: Sendable {
        case deployed(DeploymentInfo)
        case upToDate(String)
    }

    private let store: DeployStore
    private let keychain: KeychainStore
    private let url: URL
    private let session: URLSession
    private let lock = NSLock()
    private var configs: [String: Config]
    private var syncing: Set<String> = []
    private var pollTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "pocketlab", category: "GitHubSync")
    var onDeploy: (@Sendable (String) -> Void)?
    /// Called after any connection or its sync status changed.
    var onChange: (@Sendable () -> Void)?

    static let maxAssetBytes = 50 * 1024 * 1024

    init(store: DeployStore, root: URL, keychain: KeychainStore = KeychainStore(service: "dev.pocketlab.github"),
         configuration: URLSessionConfiguration = .ephemeral) {
        self.store = store
        self.keychain = keychain
        self.url = root.appendingPathComponent("github.json")
        configuration.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: configuration)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.configs = (try? decoder.decode([String: Config].self, from: Data(contentsOf: url))) ?? [:]
    }

    // MARK: - Polling

    func startPolling() {
        lock.withLock {
            guard pollTask == nil else { return }
            pollTask = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    await self?.pollDue()
                    try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                }
            }
        }
    }

    func stopPolling() {
        lock.withLock {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func pollDue() async {
        let due = lock.withLock {
            configs.filter { _, config in
                guard config.intervalMinutes > 0 else { return false }
                guard let last = config.lastCheck else { return true }
                return Date().timeIntervalSince(last) >= Double(config.intervalMinutes) * 60
            }.map(\.key)
        }
        for project in due {
            _ = try? await sync(project: project)
        }
    }

    // MARK: - Sync

    func config(for project: String) -> Config? {
        lock.withLock { configs[project] }
    }

    func allConfigs() -> [String: Config] {
        lock.withLock { configs }
    }

    func hasToken(for project: String) -> Bool {
        keychain.get(project) != nil
    }

    func setConfig(_ config: Config, token: String?, project: String) {
        lock.withLock { configs[project] = config }
        if let token {
            if token.isEmpty { keychain.delete(project) } else { keychain.setString(token, for: project) }
        }
        save()
    }

    func remove(project: String) {
        lock.withLock { _ = configs.removeValue(forKey: project) }
        keychain.delete(project)
        save()
    }

    /// Deploys the latest release of `config.repo` and saves the connection only if that worked.
    /// `token`: nil keeps the stored token, an empty string removes it.
    @discardableResult
    func connect(project: String, config: Config, token: String?) async throws -> SyncResult {
        guard DeployStore.isValidProjectName(project) else { throw DeployStore.StoreError.invalidName(project) }
        try begin(project)
        defer { end(project) }
        var config = config
        config.lastError = nil
        let result = try await pull(project: project, config: &config, token: token ?? keychain.getString(project))
        config.lastCheck = Date()
        setConfig(config, token: token, project: project)
        return result
    }

    @discardableResult
    func sync(project: String) async throws -> SyncResult {
        guard var config = config(for: project) else {
            throw DeployStore.StoreError.notFound("GitHub config for \(project)")
        }
        try begin(project)
        defer { end(project) }
        let outcome: Result<SyncResult, Error>
        do {
            outcome = .success(try await pull(project: project, config: &config, token: keychain.getString(project)))
            config.lastError = nil
        } catch {
            outcome = .failure(error)
            config.lastError = Self.message(for: error)
        }
        config.lastCheck = Date()
        let final = config
        lock.withLock {
            // Settings may have been edited or removed while the download ran.
            guard var stored = configs[project], stored.repo == final.repo else { return }
            stored.lastAssetID = final.lastAssetID
            stored.lastTag = final.lastTag
            stored.lastCheck = final.lastCheck
            stored.lastError = final.lastError
            configs[project] = stored
        }
        save()
        return try outcome.get()
    }

    /// Fetches the latest release and deploys its asset unless `config` already has it.
    private func pull(project: String, config: inout Config, token: String?) async throws -> SyncResult {
        let release = try await latestRelease(of: config.repo, token: token)
        guard let asset = release.assets.first(where: { $0.name == config.asset }) else {
            throw SyncError("Release \(release.tag_name) has no file named \(config.asset).")
        }
        if asset.id == config.lastAssetID { return .upToDate(release.tag_name) }
        guard asset.size <= Self.maxAssetBytes else { throw SyncError("\(config.asset) is larger than 50 MB.") }
        guard let assetURL = URL(string: asset.url) else { throw SyncError("GitHub returned an invalid download address.") }
        var request = URLRequest(url: assetURL)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        Self.authorize(&request, token: token)
        // Asset downloads redirect to a pre-signed storage URL that rejects our Authorization header.
        let (data, response) = try await session.data(for: request, delegate: StripAuthOnRedirect())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw SyncError("Downloading \(config.asset) failed with status \(status).") }
        let info = try store.deploy(project: project, zip: data, label: release.tag_name)
        config.lastAssetID = asset.id
        config.lastTag = release.tag_name
        onDeploy?(project)
        let repo = config.repo
        logger.info("Synced \(project) from \(repo)@\(release.tag_name)")
        return .deployed(info)
    }

    /// One sync per project at a time, so polling and a manual sync can't deploy the same release twice.
    private func begin(_ project: String) throws {
        guard lock.withLock({ syncing.insert(project).inserted }) else {
            throw SyncError("A sync for \(project) is already running.")
        }
    }

    private func end(_ project: String) {
        lock.withLock { _ = syncing.remove(project) }
    }

    /// Accepts `owner/name` or a github.com URL and returns `owner/name`.
    static func normalizedRepo(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "www.", "github.com/", "git@github.com:"] where text.lowercased().hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        while text.hasSuffix("/") { text.removeLast() }
        if text.hasSuffix(".git") { text.removeLast(4) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".."
                && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
        }) else { return nil }
        return text
    }

    static func message(for error: Error) -> String {
        (error as? URLError)?.localizedDescription ?? String(describing: error)
    }

    // MARK: - Management API

    func handleAPI(method: String, project: String, action: String?, body: Data) async -> HTTPResponse {
        guard DeployStore.isValidProjectName(project) else { return .error(400, "Invalid project name") }
        switch (method, action) {
        case ("GET", nil):
            guard let config = config(for: project) else { return .error(404, "Not configured") }
            return .json(200, PublicConfig(config: config, hasToken: keychain.get(project) != nil))

        case ("PUT", nil):
            struct Body: Decodable {
                var repo: String
                var asset: String?
                var intervalMinutes: Int?
                /// Fine-grained, read-only token for private repos. Empty string removes it.
                var token: String?
            }
            guard let body = try? JSONDecoder().decode(Body.self, from: body) else {
                return .error(400, "Expected {\"repo\":\"owner/name\",\"asset\":\"pocket.zip\",\"intervalMinutes\":5,\"token\":\"…\"}")
            }
            guard let repo = Self.normalizedRepo(body.repo) else {
                return .error(400, "repo must look like owner/name")
            }
            var config = self.config(for: project) ?? Config(repo: repo)
            if config.repo != repo { config = Config(repo: repo) }
            config.asset = body.asset ?? config.asset
            config.intervalMinutes = max(0, body.intervalMinutes ?? config.intervalMinutes)
            setConfig(config, token: body.token, project: project)
            return .json(200, PublicConfig(config: config, hasToken: keychain.get(project) != nil))

        case ("DELETE", nil):
            remove(project: project)
            return HTTPResponse(status: 204)

        case ("POST", "sync"):
            do {
                switch try await sync(project: project) {
                case .deployed(let info): return .json(201, info)
                case .upToDate(let tag): return .json(200, ["status": "up-to-date", "tag": tag])
                }
            } catch {
                return .error(502, Self.message(for: error))
            }

        default:
            return .error(404, "Unknown GitHub endpoint")
        }
    }

    // MARK: - Private

    /// Drops `Authorization` when a redirect leaves the original host.
    private final class StripAuthOnRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            var redirected = request
            if request.url?.host != task.originalRequest?.url?.host {
                redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(redirected)
        }
    }

    private struct SyncError: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    private func latestRelease(of repo: String, token: String?) async throws -> Release {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        Self.authorize(&request, token: token)
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200:
            return try JSONDecoder().decode(Release.self, from: data)
        case 401:
            throw SyncError("GitHub rejected the access token. It may be wrong or expired.")
        case 403, 429:
            throw SyncError("GitHub refused the request. The rate limit may be used up, or the token can’t read this repository.")
        case 404:
            throw SyncError("No release found for \(repo). Check the name and that the workflow has finished. Private repositories need an access token.")
        case let status:
            throw SyncError("GitHub returned status \(status).")
        }
    }

    private static func authorize(_ request: inout URLRequest, token: String?) {
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    private func save() {
        let snapshot = lock.withLock { configs }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(snapshot).write(to: url, options: .atomic)
        onChange?()
    }
}
