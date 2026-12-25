import Foundation

/// Resolves which project handles a request.
///
/// Precedence (deterministic):
/// 1. Exact domain from a project's `manifest.domains`.
/// 2. Wildcard domain (`*.example.lan`), longest suffix wins.
/// 3. First DNS label of the Host equals a project name (`site.lan` → `site`).
/// 4. Path prefix `/<project>/…` (for clients without local DNS, e.g. raw IP access).
/// 5. Default project.
nonisolated struct Router: Sendable {
    nonisolated struct Match: Equatable, Sendable {
        var project: String
        /// Path inside the project, always starting with `/` (still percent-encoded).
        var path: String
        /// Prefix stripped from the original path (e.g. `/site`), or empty.
        var mountPrefix: String
        /// Set when the client should be redirected (e.g. `/site` → `/site/`).
        var redirect: String?
    }

    /// project name → extra domains.
    var domains: [String: [String]]
    var defaultProject: String?

    init(domains: [String: [String]], defaultProject: String?) {
        self.domains = domains
        self.defaultProject = defaultProject
    }

    var projects: Set<String> { Set(domains.keys) }

    func resolve(host rawHost: String?, path: String, query: String = "") -> Match? {
        let host = rawHost?.lowercased() ?? ""

        if !host.isEmpty {
            // 1. Exact domain.
            for (project, list) in domains.sorted(by: { $0.key < $1.key }) where list.contains(host) {
                return Match(project: project, path: path, mountPrefix: "", redirect: nil)
            }
            // 2. Wildcard domain, longest suffix wins.
            var best: (project: String, length: Int)?
            for (project, list) in domains {
                for pattern in list where pattern.hasPrefix("*.") {
                    let suffix = String(pattern.dropFirst(1)) // ".example.lan"
                    if host.hasSuffix(suffix), host.count > suffix.count,
                       suffix.count > (best?.length ?? -1) || (suffix.count == best?.length && project < best!.project) {
                        best = (project, suffix.count)
                    }
                }
            }
            if let best { return Match(project: best.project, path: path, mountPrefix: "", redirect: nil) }

            // 3. First label as project name (only for real hostnames, not IPs).
            if !Self.isIPAddress(host), host.contains(".") {
                let label = String(host.split(separator: ".").first ?? "")
                if projects.contains(label) {
                    return Match(project: label, path: path, mountPrefix: "", redirect: nil)
                }
            }
        }

        // 4. Path prefix.
        let segments = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: true)
        if let first = segments.first.map(String.init), projects.contains(first) {
            let prefix = "/" + first
            if path == prefix {
                let q = query.isEmpty ? "" : "?" + query
                return Match(project: first, path: "/", mountPrefix: prefix, redirect: prefix + "/" + q)
            }
            let rest = String(path.dropFirst(prefix.count))
            if rest.hasPrefix("/") {
                return Match(project: first, path: rest, mountPrefix: prefix, redirect: nil)
            }
        }

        // 5. Default project.
        if let fallback = defaultProject ?? (projects.count == 1 ? projects.first : nil), projects.contains(fallback) {
            return Match(project: fallback, path: path, mountPrefix: "", redirect: nil)
        }
        return nil
    }

    static func isIPAddress(_ host: String) -> Bool {
        if host.hasPrefix("[") || host.contains(":") { return true }
        let parts = host.split(separator: ".")
        return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
    }
}
