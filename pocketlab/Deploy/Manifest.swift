import Foundation

/// `manifest.json` at the root of a deployment bundle. Every field is optional:
/// a bundle without a manifest is served as a static site.
///
/// ```json
/// {
///   "static": "public",
///   "spa": true,
///   "functions": { "runtime": "js", "entry": "api/index.js", "route": "/api" },
///   "proxy": { "upstream": "http://192.168.1.10:3000" },
///   "domains": ["blog.lan"]
/// }
/// ```
nonisolated struct Manifest: Codable, Equatable, Sendable {
    nonisolated struct Functions: Codable, Equatable, Sendable {
        enum Runtime: String, Codable, Sendable { case js, wasm }
        var runtime: Runtime
        /// Bundle-relative path of the entry module.
        var entry: String
        /// Path prefix handled by the function. Defaults to `/api` when the project
        /// also has static files, otherwise `/`.
        var route: String?
    }

    nonisolated struct Proxy: Codable, Equatable, Sendable {
        /// Base URL of the upstream, e.g. `http://192.168.1.10:3000`.
        var upstream: String
        /// Forward the client's Host header instead of the upstream's (default false).
        var preserveHost: Bool?
        /// Upstream timeout in seconds (default 30).
        var timeout: Double?
    }

    /// Directory with static files, relative to the bundle root.
    var staticDir: String?
    /// Serve `index.html` for unknown paths (single-page apps).
    var spa: Bool?
    /// Resolve `/about` to `/about.html` (default true).
    var cleanURLs: Bool?
    var functions: Functions?
    var proxy: Proxy?
    /// Extra hostnames routed to this project.
    var domains: [String]?

    enum CodingKeys: String, CodingKey {
        case staticDir = "static"
        case spa, cleanURLs, functions, proxy, domains
    }

    static let fileName = "manifest.json"

    enum ValidationError: Error, CustomStringConvertible {
        case invalid(String)
        var description: String {
            switch self { case .invalid(let s): return "Invalid manifest: \(s)" }
        }
    }

    /// The effective kind, used for display.
    var kind: String {
        if proxy != nil { return "proxy" }
        if let functions { return staticDir != nil ? "hybrid-\(functions.runtime.rawValue)" : "function-\(functions.runtime.rawValue)" }
        return "static"
    }

    /// Effective route prefix for functions.
    var functionRoute: String {
        if let route = functions?.route, !route.isEmpty {
            return route.hasPrefix("/") ? route : "/" + route
        }
        return staticDir == nil ? "/" : "/api"
    }

    /// Validates the manifest against the extracted bundle at `root`, filling defaults.
    func validated(bundleRoot root: URL) throws -> Manifest {
        var manifest = self
        let fm = FileManager.default

        if proxy != nil && functions != nil {
            throw ValidationError.invalid("a project cannot be both a proxy and a function")
        }

        if let dir = staticDir {
            let clean = try relative(dir, field: "static")
            var isDir: ObjCBool = false
            let path = clean.isEmpty ? root.path : root.appendingPathComponent(clean).path
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                throw ValidationError.invalid("static directory '\(dir)' not found")
            }
            manifest.staticDir = clean
        } else if functions == nil && proxy == nil {
            // Pure static bundle: prefer ./public if it exists, else the root.
            var isDir: ObjCBool = false
            let publicPath = root.appendingPathComponent("public").path
            manifest.staticDir = fm.fileExists(atPath: publicPath, isDirectory: &isDir) && isDir.boolValue
                && !fm.fileExists(atPath: root.appendingPathComponent("index.html").path) ? "public" : ""
        }

        if let functions {
            let entry = try relative(functions.entry, field: "functions.entry")
            guard !entry.isEmpty, fm.fileExists(atPath: root.appendingPathComponent(entry).path) else {
                throw ValidationError.invalid("function entry '\(functions.entry)' not found")
            }
            manifest.functions?.entry = entry
        }

        if let proxy {
            guard let url = URL(string: proxy.upstream), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", url.host != nil else {
                throw ValidationError.invalid("proxy.upstream must be an http(s) URL")
            }
        }

        if let domains {
            for domain in domains where !Self.isValidHostname(domain) {
                throw ValidationError.invalid("invalid domain '\(domain)'")
            }
            manifest.domains = domains.map { $0.lowercased() }
        }
        return manifest
    }

    private func relative(_ path: String, field: String) throws -> String {
        do {
            return try ZipExtractor.sanitize(path)
        } catch {
            throw ValidationError.invalid("\(field) must be a relative path inside the bundle")
        }
    }

    static func isValidHostname(_ host: String) -> Bool {
        let labels = host.lowercased().split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty, host.count <= 253 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" || $0 == "*" }
        }
    }
}
