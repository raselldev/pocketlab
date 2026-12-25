import Foundation
import Network

/// Forwards requests to a fixed upstream (from the project's manifest) over a raw
/// `NWConnection`, so headers like `Host` and `Content-Encoding` pass through untouched.
///
/// - Hop-by-hop headers are removed in both directions (RFC 9110 §7.6.1).
/// - `X-Forwarded-For/-Proto/-Host` are added.
/// - One upstream connection per request (`Connection: close`).
/// - Response bodies are streamed (Content-Length, chunked, or until close).
nonisolated final class ReverseProxy: @unchecked Sendable {
    static let hopByHop: Set<String> = [
        "connection", "keep-alive", "proxy-connection", "proxy-authenticate", "proxy-authorization",
        "te", "trailer", "transfer-encoding", "upgrade",
    ]

    /// Responses up to this size are buffered and sent with Content-Length; larger ones are streamed.
    var bufferThreshold = 2 * 1024 * 1024

    func handle(_ request: HTTPRequest, deployment: ActiveDeployment, match: Router.Match) async -> HTTPResponse {
        guard let proxy = deployment.manifest.proxy,
              let upstream = URL(string: proxy.upstream),
              let host = upstream.host else {
            return .error(502, "Proxy upstream is not configured")
        }
        let isTLS = upstream.scheme?.lowercased() == "https"
        let port = upstream.port ?? (isTLS ? 443 : 80)
        let timeout = proxy.timeout ?? 30

        // Build the upstream request line: upstream base path + project-relative path.
        var basePath = upstream.path
        if basePath.hasSuffix("/") { basePath.removeLast() }
        let query = request.queryString.isEmpty ? "" : "?" + request.queryString
        let target = basePath + match.path + query

        var headers = HTTPHeaders()
        let connectionTokens = Set(request.headers.tokens("Connection"))
        for field in request.headers {
            let name = field.name.lowercased()
            if Self.hopByHop.contains(name) || connectionTokens.contains(name) { continue }
            if name == "host" || name == "content-length" || name == "expect" { continue }
            headers.add(field.name, field.value)
        }
        let defaultPort = (isTLS && port == 443) || (!isTLS && port == 80)
        let upstreamHost = defaultPort ? host : "\(host):\(port)"
        headers["Host"] = (proxy.preserveHost ?? false) ? (request.headers["Host"] ?? upstreamHost) : upstreamHost
        let forwardedFor = [request.headers["X-Forwarded-For"], request.remoteAddress].compactMap { $0 }.joined(separator: ", ")
        headers["X-Forwarded-For"] = forwardedFor
        headers["X-Forwarded-Proto"] = request.headers["X-Forwarded-Proto"] ?? "http"
        if let originalHost = request.headers["Host"] { headers["X-Forwarded-Host"] = originalHost }
        if !request.body.isEmpty || ["POST", "PUT", "PATCH"].contains(request.method) {
            headers["Content-Length"] = String(request.body.count)
        }
        headers["Connection"] = "close"

        var head = "\(request.method) \(target.isEmpty ? "/" : target) HTTP/1.1\r\n"
        for field in headers { head += "\(field.name): \(field.value)\r\n" }
        head += "\r\n"

        let connection = UpstreamConnection(host: host, port: UInt16(port), tls: isTLS, timeout: timeout)
        do {
            try await connection.connect()
            try await connection.send(Data(head.utf8) + request.body)
            return try await readResponse(connection, method: request.method)
        } catch {
            connection.cancel()
            let message = (error as? UpstreamConnection.Failure)?.description ?? error.localizedDescription
            return .error(message.contains("timed out") ? 504 : 502, "Upstream error: \(message)")
        }
    }

    private func readResponse(_ connection: UpstreamConnection, method: String) async throws -> HTTPResponse {
        // Status line + headers.
        let headData = try await connection.readUntil(Data("\r\n\r\n".utf8), limit: 64 * 1024)
        let lines = String(decoding: headData, as: UTF8.self).components(separatedBy: "\r\n")
        guard let statusLine = lines.first, statusLine.hasPrefix("HTTP/1."),
              let status = Int(statusLine.split(separator: " ").dropFirst().first ?? "") else {
            throw UpstreamConnection.Failure("malformed status line")
        }
        // Skip interim 1xx responses (e.g. 100 Continue).
        if (100..<200).contains(status) && status != 101 {
            return try await readResponse(connection, method: method)
        }

        var upstreamHeaders = HTTPHeaders()
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            upstreamHeaders.add(String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }

        var headers = HTTPHeaders()
        let connectionTokens = Set(upstreamHeaders.tokens("Connection"))
        for field in upstreamHeaders {
            let name = field.name.lowercased()
            if Self.hopByHop.contains(name) || connectionTokens.contains(name) || name == "content-length" { continue }
            headers.add(field.name, field.value)
        }

        let noBody = method == "HEAD" || status == 204 || status == 304
        if noBody {
            connection.cancel()
            if let length = upstreamHeaders["Content-Length"], method == "HEAD" { headers["Content-Length"] = length }
            return HTTPResponse(status: status, headers: headers)
        }

        let chunked = upstreamHeaders.tokens("Transfer-Encoding").last == "chunked"
        let length = chunked ? nil : upstreamHeaders["Content-Length"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }

        if let length, length <= bufferThreshold {
            let body = try await connection.readExactly(length)
            connection.cancel()
            return HTTPResponse(status: status, headers: headers, body: .data(body))
        }

        // Stream: re-encode to the client with chunked transfer encoding.
        let stream = AsyncStream<Data> { continuation in
            let task = Task {
                do {
                    if chunked {
                        while true {
                            let sizeLine = try await connection.readUntil(Data("\r\n".utf8), limit: 1024)
                            let sizeText = String(decoding: sizeLine, as: UTF8.self).split(separator: ";").first ?? ""
                            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16) else { break }
                            if size == 0 { break }
                            var remaining = size
                            while remaining > 0 {
                                let piece = try await connection.read(max: min(remaining, 64 * 1024))
                                remaining -= piece.count
                                continuation.yield(piece)
                            }
                            _ = try await connection.readExactly(2) // CRLF after chunk
                        }
                    } else if var remaining = length {
                        while remaining > 0 {
                            let piece = try await connection.read(max: min(remaining, 64 * 1024))
                            remaining -= piece.count
                            continuation.yield(piece)
                        }
                    } else {
                        // Read until the upstream closes.
                        while let piece = try await connection.readOrEOF(max: 64 * 1024) {
                            continuation.yield(piece)
                        }
                    }
                } catch {
                    // Upstream broke mid-body; end the stream (client sees a truncated chunked body).
                }
                connection.cancel()
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                connection.cancel()
            }
        }
        return HTTPResponse(status: status, headers: headers, body: .stream(stream))
    }
}

/// Buffered async reader/writer over an outbound `NWConnection`.
nonisolated final class UpstreamConnection: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "pocketlab.upstream")
    private let timeout: TimeInterval
    private var buffer = Data()
    private var eof = false

    init(host: String, port: UInt16, tls: Bool, timeout: TimeInterval) {
        let parameters: NWParameters = tls ? .tls : .tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = Int(timeout)
        }
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 80, using: parameters)
        self.timeout = timeout
    }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var resumed = false
            let resume: (Result<Void, Error>) -> Void = { result in
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: resume(.success(()))
                case .failed(let error): resume(.failure(Failure(error.localizedDescription)))
                case .waiting(let error): resume(.failure(Failure(error.localizedDescription)))
                case .cancelled: resume(.failure(Failure("cancelled")))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                resume(.failure(Failure("connect timed out")))
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: Failure(error.localizedDescription)) }
                else { continuation.resume() }
            })
        }
    }

    func cancel() {
        connection.cancel()
    }

    /// Reads until `delimiter`, returning bytes before it (delimiter consumed).
    func readUntil(_ delimiter: Data, limit: Int) async throws -> Data {
        while true {
            if let range = buffer.range(of: delimiter) {
                let result = buffer[buffer.startIndex..<range.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return Data(result)
            }
            if buffer.count > limit { throw Failure("upstream header too large") }
            guard try await fill() else { throw Failure("upstream closed connection") }
        }
    }

    func readExactly(_ count: Int) async throws -> Data {
        while buffer.count < count {
            guard try await fill() else { throw Failure("upstream closed connection early") }
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
    }

    func read(max: Int) async throws -> Data {
        if buffer.isEmpty {
            guard try await fill() else { throw Failure("upstream closed connection early") }
        }
        let result = buffer.prefix(max)
        buffer.removeFirst(result.count)
        return Data(result)
    }

    func readOrEOF(max: Int) async throws -> Data? {
        if buffer.isEmpty {
            guard try await fill() else { return nil }
        }
        let result = buffer.prefix(max)
        buffer.removeFirst(result.count)
        return Data(result)
    }

    /// Appends more bytes to the buffer. Returns false at EOF.
    private func fill() async throws -> Bool {
        if eof { return false }
        let timeout = self.timeout
        let (data, isComplete): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
            nonisolated(unsafe) var resumed = false
            nonisolated(unsafe) let timer = DispatchWorkItem { [connection] in
                guard !resumed else { return }
                resumed = true
                connection.cancel()
                continuation.resume(throwing: Failure("upstream read timed out"))
            }
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [queue] data, _, isComplete, error in
                queue.async {
                    timer.cancel()
                    guard !resumed else { return }
                    resumed = true
                    if let error, data == nil {
                        continuation.resume(throwing: Failure(error.localizedDescription))
                    } else {
                        continuation.resume(returning: (data, isComplete))
                    }
                }
            }
        }
        if let data, !data.isEmpty { buffer.append(data) }
        if isComplete { eof = true }
        return !(data?.isEmpty ?? true) || !isComplete
    }
}
