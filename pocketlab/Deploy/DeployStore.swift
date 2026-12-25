import Foundation
import os

nonisolated struct DeploymentInfo: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var project: String
    var createdAt: Date
    var fileCount: Int
    var bytes: UInt64
    var kind: String
    /// Optional free-form label, e.g. a git commit SHA.
    var label: String?
}

nonisolated struct ProjectSummary: Codable, Equatable, Sendable, Identifiable {
    var id: String { name }
    var name: String
    var active: DeploymentInfo?
    var deployments: [DeploymentInfo]
    var domains: [String]
}

/// A project's currently active deployment, resolved for serving.
nonisolated struct ActiveDeployment: Sendable {
    var info: DeploymentInfo
    var manifest: Manifest
    /// Bundle root directory.
    var root: URL

    var staticRoot: URL? {
        guard let dir = manifest.staticDir else { return nil }
        return dir.isEmpty ? root : root.appendingPathComponent(dir, isDirectory: true)
    }
}

/// Versioned on-disk storage for deployments with atomic activation and rollback.
///
/// Layout:
/// ```
/// <root>/staging/<uuid>/                     extraction in progress
/// <root>/projects/<name>/releases/<id>/      bundle files
/// <root>/projects/<name>/releases/<id>.json  DeploymentInfo
/// <root>/projects/<name>/current             active deployment id
/// ```
nonisolated final class DeployStore: @unchecked Sendable {
    enum StoreError: Error, CustomStringConvertible {
        case invalidName(String)
        case notFound(String)
        case conflict(String)

        var description: String {
            switch self {
            case .invalidName(let s): return "Invalid project name '\(s)'. Use 1-40 chars: a-z, 0-9, '-'."
            case .notFound(let s): return "Not found: \(s)"
            case .conflict(let s): return s
            }
        }
    }

    let root: URL
    let keepReleases: Int
    var zipLimits = ZipExtractor.Limits()

    private let lock = NSLock()
    /// Serializes deploy/rollback/delete so concurrent uploads can't interleave.
    private let mutation = NSRecursiveLock()
    private var active: [String: ActiveDeployment] = [:]
    private let fm = FileManager.default
    private let logger = Logger(subsystem: "pocketlab", category: "DeployStore")

    /// Called after any change (deploy, rollback, delete).
    var onChange: (@Sendable () -> Void)?

    init(root: URL, keepReleases: Int = 5) {
        self.root = root
        self.keepReleases = keepReleases
        try? fm.createDirectory(at: projectsDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: stagingDir) // Leftovers from interrupted deploys.
        try? fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        reloadActive()
    }

    static func defaultRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PocketServer", isDirectory: true)
    }

    static func isValidProjectName(_ name: String) -> Bool {
        (1...40).contains(name.count)
            && name.allSatisfy { ($0.isASCII && ($0.isLowercase || $0.isNumber)) || $0 == "-" }
            && !name.hasPrefix("-") && !name.hasSuffix("-")
    }

    // MARK: - Queries

    func activeDeployment(for project: String) -> ActiveDeployment? {
        lock.withLock { active[project] }
    }

    func allActive() -> [String: ActiveDeployment] {
        lock.withLock { active }
    }

    func projects() -> [ProjectSummary] {
        let names = (try? fm.contentsOfDirectory(atPath: projectsDir.path)) ?? []
        return names.filter(Self.isValidProjectName).sorted().map { name in
            let current = lock.withLock { active[name] }
            return ProjectSummary(
                name: name,
                active: current?.info,
                deployments: releases(of: name),
                domains: current?.manifest.domains ?? []
            )
        }
    }

    func releases(of project: String) -> [DeploymentInfo] {
        let dir = releasesDir(project)
        let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return files.filter { $0.hasSuffix(".json") }.compactMap { file in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent(file)) else { return nil }
            return try? decoder.decode(DeploymentInfo.self, from: data)
        }.sorted { $0.id > $1.id }
    }

    // MARK: - Mutations

    /// Extracts `zip`, validates it and makes it the active deployment of `project`.
    @discardableResult
    func deploy(project: String, zip: Data, label: String? = nil) throws -> DeploymentInfo {
        mutation.lock()
        defer { mutation.unlock() }
        guard Self.isValidProjectName(project) else { throw StoreError.invalidName(project) }

        let staging = stagingDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let fileCount = try ZipExtractor(limits: zipLimits).extract(zip, to: staging)
        guard fileCount > 0 else { throw ZipExtractor.ZipError.corrupt("archive contains no files") }

        // If everything sits in a single top-level folder (e.g. `zip -r site.zip site/`), unwrap it.
        let bundle = try unwrapSingleFolder(staging)
        let manifest = try loadManifest(in: bundle).validated(bundleRoot: bundle)

        // Ids must sort strictly after existing releases so "previous" is well defined.
        var idDate = Date()
        var id = Self.makeDeploymentID(date: idDate)
        while let latest = releases(of: project).first?.id, id <= latest {
            idDate.addTimeInterval(0.001)
            id = Self.makeDeploymentID(date: idDate)
        }
        let info = DeploymentInfo(
            id: id,
            project: project,
            createdAt: Date(),
            fileCount: fileCount,
            bytes: directorySize(bundle),
            kind: manifest.kind,
            label: label
        )

        let releases = releasesDir(project)
        try fm.createDirectory(at: releases, withIntermediateDirectories: true)
        let releaseDir = releases.appendingPathComponent(id, isDirectory: true)
        try fm.moveItem(at: bundle, to: releaseDir)
        try writeInfo(info, project: project)
        try activate(project: project, id: id)
        prune(project)
        logger.info("Deployed \(project) \(id) (\(fileCount) files)")
        return info
    }

    /// Activates `id`, or the release before the current one when `id` is nil.
    @discardableResult
    func rollback(project: String, to id: String? = nil) throws -> DeploymentInfo {
        mutation.lock()
        defer { mutation.unlock() }
        let all = releases(of: project)
        guard !all.isEmpty else { throw StoreError.notFound("project \(project)") }
        let target: DeploymentInfo
        if let id {
            guard let match = all.first(where: { $0.id == id }) else { throw StoreError.notFound("deployment \(id)") }
            target = match
        } else {
            let currentID = currentID(project)
            guard let index = all.firstIndex(where: { $0.id == currentID }), index + 1 < all.count else {
                throw StoreError.conflict("No previous deployment to roll back to")
            }
            target = all[index + 1]
        }
        try activate(project: project, id: target.id)
        return target
    }

    func deleteDeployment(project: String, id: String) throws {
        mutation.lock()
        defer { mutation.unlock() }
        guard DeployStore.isValidProjectName(project), !id.contains("/"), !id.contains("..") else {
            throw StoreError.notFound("deployment \(id)")
        }
        guard currentID(project) != id else {
            throw StoreError.conflict("Cannot delete the active deployment; roll back or delete the project")
        }
        let dir = releasesDir(project)
        guard fm.fileExists(atPath: dir.appendingPathComponent(id).path) else {
            throw StoreError.notFound("deployment \(id)")
        }
        try? fm.removeItem(at: dir.appendingPathComponent(id))
        try? fm.removeItem(at: dir.appendingPathComponent("\(id).json"))
        onChange?()
    }

    func deleteProject(_ project: String) throws {
        mutation.lock()
        defer { mutation.unlock() }
        guard Self.isValidProjectName(project) else { throw StoreError.invalidName(project) }
        let dir = projectsDir.appendingPathComponent(project, isDirectory: true)
        guard fm.fileExists(atPath: dir.path) else { throw StoreError.notFound("project \(project)") }
        lock.withLock { _ = active.removeValue(forKey: project) }
        try fm.removeItem(at: dir)
        onChange?()
    }

    // MARK: - Private

    private var projectsDir: URL { root.appendingPathComponent("projects", isDirectory: true) }
    private var stagingDir: URL { root.appendingPathComponent("staging", isDirectory: true) }

    private func releasesDir(_ project: String) -> URL {
        projectsDir.appendingPathComponent(project, isDirectory: true).appendingPathComponent("releases", isDirectory: true)
    }

    private func currentFile(_ project: String) -> URL {
        projectsDir.appendingPathComponent(project, isDirectory: true).appendingPathComponent("current")
    }

    private func currentID(_ project: String) -> String? {
        guard let data = try? Data(contentsOf: currentFile(project)) else { return nil }
        let id = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    private func activate(project: String, id: String) throws {
        let release = releasesDir(project).appendingPathComponent(id, isDirectory: true)
        let manifest = try loadManifest(in: release).validated(bundleRoot: release)
        guard let info = releases(of: project).first(where: { $0.id == id }) else {
            throw StoreError.notFound("deployment \(id)")
        }
        // Atomic write: readers see either the old or the new id.
        try Data(id.utf8).write(to: currentFile(project), options: .atomic)
        lock.withLock {
            active[project] = ActiveDeployment(info: info, manifest: manifest, root: release)
        }
        onChange?()
    }

    private func reloadActive() {
        var loaded: [String: ActiveDeployment] = [:]
        let names = (try? fm.contentsOfDirectory(atPath: projectsDir.path)) ?? []
        for name in names where Self.isValidProjectName(name) {
            guard let id = currentID(name),
                  let info = releases(of: name).first(where: { $0.id == id }) else { continue }
            let release = releasesDir(name).appendingPathComponent(id, isDirectory: true)
            guard let manifest = try? loadManifest(in: release).validated(bundleRoot: release) else { continue }
            loaded[name] = ActiveDeployment(info: info, manifest: manifest, root: release)
        }
        lock.withLock { active = loaded }
    }

    private func loadManifest(in bundle: URL) throws -> Manifest {
        let url = bundle.appendingPathComponent(Manifest.fileName)
        guard fm.fileExists(atPath: url.path) else { return Manifest() }
        do {
            return try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: url))
        } catch {
            throw Manifest.ValidationError.invalid("manifest.json could not be parsed: \(error.localizedDescription)")
        }
    }

    private func unwrapSingleFolder(_ dir: URL) throws -> URL {
        let items = try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }
        guard items.count == 1 else { return dir }
        var isDir: ObjCBool = false
        let only = dir.appendingPathComponent(items[0], isDirectory: true)
        guard fm.fileExists(atPath: only.path, isDirectory: &isDir), isDir.boolValue else { return dir }
        return only
    }

    private func writeInfo(_ info: DeploymentInfo, project: String) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(info).write(to: releasesDir(project).appendingPathComponent("\(info.id).json"), options: .atomic)
    }

    private func prune(_ project: String) {
        let current = currentID(project)
        let all = releases(of: project)
        guard all.count > keepReleases else { return }
        for old in all.dropFirst(keepReleases) where old.id != current {
            let dir = releasesDir(project)
            try? fm.removeItem(at: dir.appendingPathComponent(old.id))
            try? fm.removeItem(at: dir.appendingPathComponent("\(old.id).json"))
        }
    }

    private func directorySize(_ dir: URL) -> UInt64 {
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            total += UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    /// Sortable, unique id like `20261224-153012-3f9a`.
    static func makeDeploymentID(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let suffix = String(UInt16.random(in: 0...UInt16.max), radix: 16)
        return formatter.string(from: date) + "-" + String(repeating: "0", count: 4 - suffix.count) + suffix
    }
}
