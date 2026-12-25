import Foundation

/// Serves files from a deployment's static directory.
nonisolated struct StaticFileHandler: Sendable {
    var spa = false
    var cleanURLs = true

    /// Files that must never be served even when they sit in the static root.
    static let hiddenFiles: Set<String> = ["manifest.json", "pocket.json"]

    /// - Parameters:
    ///   - request: incoming request.
    ///   - root: static root directory.
    ///   - path: request path relative to the project (percent-encoded, starts with `/`).
    func handle(_ request: HTTPRequest, root: URL, path: String) -> HTTPResponse {
        guard request.method == "GET" || request.method == "HEAD" else {
            var response = HTTPResponse.error(405)
            response.headers["Allow"] = "GET, HEAD"
            return response
        }
        guard let components = Self.safeComponents(path) else {
            return .error(400, "Invalid path")
        }
        let fm = FileManager.default
        let base = components.isEmpty ? root : root.appendingPathComponent(components.joined(separator: "/"))

        var candidates: [URL] = []
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: base.path, isDirectory: &isDir) {
            if isDir.boolValue {
                // `/docs` → `/docs/` so relative links in index.html resolve correctly.
                if !path.hasSuffix("/") && !components.isEmpty {
                    var response = HTTPResponse(status: 301)
                    let query = request.queryString.isEmpty ? "" : "?" + request.queryString
                    response.headers["Location"] = request.path + "/" + query
                    return response
                }
                candidates.append(base.appendingPathComponent("index.html"))
            } else {
                candidates.append(base)
            }
        } else if cleanURLs, let last = components.last, !last.contains(".") {
            candidates.append(base.appendingPathExtension("html"))
        }

        for url in candidates where Self.isRegularFile(url) {
            return fileResponse(url, request: request, status: 200)
        }

        if spa, Self.acceptsHTML(request) {
            let index = root.appendingPathComponent("index.html")
            if Self.isRegularFile(index) { return fileResponse(index, request: request, status: 200) }
        }
        let notFound = root.appendingPathComponent("404.html")
        if Self.isRegularFile(notFound) { return fileResponse(notFound, request: request, status: 404) }
        return .error(404)
    }

    /// Decodes and validates path segments. Returns nil for traversal attempts or hidden files.
    static func safeComponents(_ path: String) -> [String]? {
        var result: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let segment = String(raw).removingPercentEncoding else { return nil }
            if segment == "." || segment == ".." { return nil }
            if segment.contains("/") || segment.contains("\\") || segment.contains("\0") { return nil }
            // Dotfiles are private, except the well-known directory.
            if segment.hasPrefix(".") && !(result.isEmpty && segment == ".well-known") { return nil }
            result.append(segment)
        }
        if result.count == 1, hiddenFiles.contains(result[0]) { return nil }
        return result
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
    }

    private static func acceptsHTML(_ request: HTTPRequest) -> Bool {
        guard let accept = request.headers["Accept"] else { return true }
        return accept.contains("text/html") || accept.contains("*/*")
    }

    private func fileResponse(_ url: URL, request: HTTPRequest, status: Int) -> HTTPResponse {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = UInt64(values?.fileSize ?? 0)
        let modified = values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
        // The path contains the deployment id, so identical files in different deployments get different ETags.
        let etag = "\"\(String(size, radix: 16))-\(String(Int(modified.timeIntervalSince1970), radix: 16))-\(String(Self.fnv1a(url.path), radix: 16))\""

        var headers = HTTPHeaders()
        headers["Content-Type"] = MIMETypes.type(forExtension: url.pathExtension)
        headers["ETag"] = etag
        headers["Last-Modified"] = Self.httpDate(modified)
        headers["Cache-Control"] = url.pathExtension == "html" ? "no-cache" : "public, max-age=300"
        headers["X-Content-Type-Options"] = "nosniff"

        if status == 200, let match = request.headers["If-None-Match"],
           match.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }).contains(where: { $0 == etag || $0 == "*" }) {
            return HTTPResponse(status: 304, headers: headers)
        }
        return HTTPResponse(status: status, headers: headers, body: .file(url, offset: 0, length: size))
    }

    /// FNV-1a 64-bit hash (stable across launches, unlike `hashValue`).
    static func fnv1a(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01B3
        }
        return hash
    }

    static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }
}

nonisolated enum MIMETypes {
    private static let table: [String: String] = [
        "html": "text/html; charset=utf-8",
        "htm": "text/html; charset=utf-8",
        "css": "text/css; charset=utf-8",
        "js": "text/javascript; charset=utf-8",
        "mjs": "text/javascript; charset=utf-8",
        "json": "application/json; charset=utf-8",
        "map": "application/json; charset=utf-8",
        "webmanifest": "application/manifest+json",
        "txt": "text/plain; charset=utf-8",
        "md": "text/markdown; charset=utf-8",
        "xml": "application/xml; charset=utf-8",
        "csv": "text/csv; charset=utf-8",
        "svg": "image/svg+xml",
        "png": "image/png",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "gif": "image/gif",
        "webp": "image/webp",
        "avif": "image/avif",
        "ico": "image/x-icon",
        "woff": "font/woff",
        "woff2": "font/woff2",
        "ttf": "font/ttf",
        "otf": "font/otf",
        "mp4": "video/mp4",
        "webm": "video/webm",
        "mp3": "audio/mpeg",
        "wav": "audio/wav",
        "pdf": "application/pdf",
        "wasm": "application/wasm",
        "zip": "application/zip",
    ]

    static func type(forExtension ext: String) -> String {
        table[ext.lowercased()] ?? "application/octet-stream"
    }
}
