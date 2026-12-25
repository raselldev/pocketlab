import Foundation

/// Ordered, case-insensitive HTTP header collection.
nonisolated struct HTTPHeaders: Sequence, Sendable, Equatable {
    private(set) var fields: [(name: String, value: String)] = []

    init(_ fields: [(String, String)] = []) {
        self.fields = fields.map { (name: $0.0, value: $0.1) }
    }

    subscript(name: String) -> String? {
        get { fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value }
        set {
            remove(name)
            if let newValue { fields.append((name: name, value: newValue)) }
        }
    }

    func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    func contains(_ name: String) -> Bool { self[name] != nil }

    mutating func add(_ name: String, _ value: String) {
        fields.append((name: name, value: value))
    }

    mutating func remove(_ name: String) {
        fields.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Comma-separated tokens of a header, lowercased (e.g. `Connection: keep-alive, Upgrade`).
    func tokens(_ name: String) -> [String] {
        values(name)
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }

    func makeIterator() -> IndexingIterator<[(name: String, value: String)]> {
        fields.makeIterator()
    }

    static func == (lhs: HTTPHeaders, rhs: HTTPHeaders) -> Bool {
        lhs.fields.elementsEqual(rhs.fields) { $0.name == $1.name && $0.value == $1.value }
    }
}

nonisolated struct HTTPRequest: Sendable {
    var method: String
    /// Raw request target, e.g. `/a/b?x=1`.
    var target: String
    var version: String
    var headers: HTTPHeaders
    var body: Data
    /// Address of the client, filled in by the connection.
    var remoteAddress: String = ""

    init(method: String, target: String, version: String = "HTTP/1.1",
         headers: HTTPHeaders = HTTPHeaders(), body: Data = Data()) {
        self.method = method
        self.target = target
        self.version = version
        self.headers = headers
        self.body = body
    }

    /// Path component of the target (still percent-encoded).
    var path: String {
        if let q = target.firstIndex(of: "?") { return String(target[..<q]) }
        return target
    }

    /// Raw query string without `?`, or empty.
    var queryString: String {
        if let q = target.firstIndex(of: "?") { return String(target[target.index(after: q)...]) }
        return ""
    }

    var query: [String: String] {
        var result: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            let key = parts[0].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? parts[0]
            let value = parts.count > 1
                ? (parts[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? parts[1])
                : ""
            result[key] = value
        }
        return result
    }

    /// Host header without port, lowercased.
    var host: String? {
        guard var host = headers["Host"]?.lowercased() else { return nil }
        if host.hasPrefix("[") {
            // IPv6 literal: [::1]:8080
            if let end = host.firstIndex(of: "]") { host = String(host[...end]) }
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[..<colon])
        }
        return host
    }

    /// Whether the connection should stay open after this request.
    var keepAlive: Bool {
        let tokens = headers.tokens("Connection")
        if version == "HTTP/1.0" { return tokens.contains("keep-alive") }
        return !tokens.contains("close")
    }
}

nonisolated struct HTTPResponse: Sendable {
    enum Body: Sendable {
        case data(Data)
        /// Stream `length` bytes of a file starting at `offset`.
        case file(URL, offset: UInt64, length: UInt64)
        /// Body produced incrementally; sent with chunked transfer encoding.
        case stream(AsyncStream<Data>)
    }

    var status: Int
    var headers: HTTPHeaders
    var body: Body

    init(status: Int, headers: HTTPHeaders = HTTPHeaders(), body: Body = .data(Data())) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    init(status: Int, contentType: String, body: Data) {
        self.init(status: status, headers: HTTPHeaders([("Content-Type", contentType)]), body: .data(body))
    }

    static func text(_ status: Int, _ text: String) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
    }

    static func json<T: Encodable>(_ status: Int, _ value: T) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data + Data("\n".utf8))
    }

    static func error(_ status: Int, _ message: String? = nil) -> HTTPResponse {
        json(status, ["error": message ?? HTTPStatus.reason(status)])
    }

    /// Number of body bytes, if known up front.
    var contentLength: UInt64? {
        switch body {
        case .data(let data): return UInt64(data.count)
        case .file(_, _, let length): return length
        case .stream: return nil
        }
    }
}

nonisolated enum HTTPStatus {
    static func reason(_ code: Int) -> String {
        switch code {
        case 100: return "Continue"
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 411: return "Length Required"
        case 413: return "Content Too Large"
        case 414: return "URI Too Long"
        case 415: return "Unsupported Media Type"
        case 422: return "Unprocessable Content"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        case 505: return "HTTP Version Not Supported"
        default: return "Status \(code)"
        }
    }
}
