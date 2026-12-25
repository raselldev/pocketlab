import Foundation

nonisolated struct ServerSettings: Codable, Equatable, Sendable {
    var trafficPort: UInt16 = 8080
    var managementPort: UInt16 = 9000
    /// Project served when the request does not match any other rule.
    var defaultProject: String?
    /// Block `fetch()` from functions to private/LAN addresses (SSRF protection).
    var blockPrivateNetworkFetch = false
    /// Keep the screen awake while the server runs.
    var keepAwake = true
    /// Advertise the management API over Bonjour.
    var advertiseBonjour = true
}

/// JSON-backed settings at `<root>/settings.json`.
nonisolated final class SettingsStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var value: ServerSettings

    init(root: URL) {
        url = root.appendingPathComponent("settings.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        value = (try? JSONDecoder().decode(ServerSettings.self, from: Data(contentsOf: url))) ?? ServerSettings()
    }

    var settings: ServerSettings {
        lock.withLock { value }
    }

    func update(_ change: (inout ServerSettings) -> Void) {
        let snapshot: ServerSettings = lock.withLock {
            change(&value)
            return value
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(snapshot).write(to: url, options: .atomic)
    }
}

/// Per-project environment variables. Plain values live in JSON; secrets live in the Keychain.
nonisolated final class EnvStore: @unchecked Sendable {
    nonisolated struct Listing: Codable, Sendable, Equatable {
        var vars: [String: String]
        /// Secret names only; values are never returned.
        var secrets: [String]
    }

    nonisolated struct Update: Codable, Sendable {
        var vars: [String: String]?
        var secrets: [String: String]?
        var remove: [String]?
    }

    private let dir: URL
    private let keychain: KeychainStore
    private let lock = NSLock()

    init(root: URL, keychain: KeychainStore = KeychainStore(service: "dev.pocketlab.secrets")) {
        dir = root.appendingPathComponent("env", isDirectory: true)
        self.keychain = keychain
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    static func isValidKey(_ key: String) -> Bool {
        guard let first = key.first, first.isLetter || first == "_", key.count <= 128 else { return false }
        return key.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
    }

    func listing(project: String) -> Listing {
        lock.withLock {
            Listing(vars: loadVars(project), secrets: secretNames(project))
        }
    }

    /// Merged environment passed to functions.
    func environment(project: String) -> [String: String] {
        lock.withLock {
            var env = loadVars(project)
            for name in secretNames(project) {
                if let value = keychain.getString(secretAccount(project, name)) { env[name] = value }
            }
            return env
        }
    }

    func apply(_ update: Update, project: String) throws {
        let keys = Array((update.vars ?? [:]).keys) + Array((update.secrets ?? [:]).keys) + (update.remove ?? [])
        if let bad = keys.first(where: { !Self.isValidKey($0) }) {
            throw Manifest.ValidationError.invalid("invalid env name '\(bad)'")
        }
        try lock.withLock {
            var vars = loadVars(project)
            for name in update.remove ?? [] {
                vars.removeValue(forKey: name)
                keychain.delete(secretAccount(project, name))
            }
            for (name, value) in update.vars ?? [:] {
                vars[name] = value
                keychain.delete(secretAccount(project, name))
            }
            for (name, value) in update.secrets ?? [:] {
                vars.removeValue(forKey: name)
                keychain.setString(value, for: secretAccount(project, name))
            }
            let data = try JSONEncoder().encode(vars)
            try data.write(to: dir.appendingPathComponent("\(project).json"), options: .atomic)
        }
    }

    func removeAll(project: String) {
        lock.withLock {
            for name in secretNames(project) { keychain.delete(secretAccount(project, name)) }
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(project).json"))
        }
    }

    private func loadVars(_ project: String) -> [String: String] {
        let url = dir.appendingPathComponent("\(project).json")
        return (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))) ?? [:]
    }

    private func secretNames(_ project: String) -> [String] {
        let prefix = "\(project)/"
        return keychain.accounts().filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
    }

    private func secretAccount(_ project: String, _ name: String) -> String {
        "\(project)/\(name)"
    }
}
