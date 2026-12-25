import Foundation

/// Limits applied while parsing a request.
nonisolated struct HTTPParserLimits: Sendable {
    var maxHeaderBytes = 16 * 1024
    var maxBodyBytes = 1 * 1024 * 1024
    var maxHeaderCount = 100
}

/// Incremental HTTP/1.1 request parser.
///
/// Feed bytes with `append(_:)`, then call `next()` until it returns `.needMoreData`.
/// Supports `Content-Length` and `Transfer-Encoding: chunked` request bodies.
nonisolated struct HTTPParser {
    enum Event: Equatable {
        case needMoreData
        /// Headers parsed and the client sent `Expect: 100-continue`; the caller should
        /// answer with `100 Continue` before the body arrives.
        case expectContinue
        case request(HTTPRequestBox)
        case failure(status: Int, message: String)
    }

    /// `HTTPRequest` wrapper so `Event` can be `Equatable` for tests.
    struct HTTPRequestBox: Equatable {
        let request: HTTPRequest
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.request.method == rhs.request.method
                && lhs.request.target == rhs.request.target
                && lhs.request.headers == rhs.request.headers
                && lhs.request.body == rhs.request.body
        }
    }

    private enum State {
        case head
        case fixedBody(head: HTTPRequest, remaining: Int)
        case chunkSize(head: HTTPRequest)
        case chunkData(head: HTTPRequest, remaining: Int)
        case chunkDataEnd(head: HTTPRequest, remaining: Int)
        case trailers(head: HTTPRequest)
        case failed
    }

    var limits: HTTPParserLimits
    private var buffer = Data()
    private var state: State = .head
    private var body = Data()

    init(limits: HTTPParserLimits = HTTPParserLimits()) {
        self.limits = limits
    }

    /// True when no partial request is buffered.
    var isIdle: Bool {
        if case .head = state { return buffer.isEmpty }
        return false
    }

    mutating func append(_ data: Data) {
        buffer.append(data)
    }

    mutating func next() -> Event {
        while true {
            switch state {
            case .failed:
                return .failure(status: 400, message: "Parser in failed state")

            case .head:
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if buffer.count > limits.maxHeaderBytes {
                        return fail(431, "Request header too large")
                    }
                    return .needMoreData
                }
                if end.lowerBound > limits.maxHeaderBytes {
                    return fail(431, "Request header too large")
                }
                let headData = buffer[buffer.startIndex..<end.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                switch parseHead(Data(headData)) {
                case .failure(let status, let message):
                    return fail(status, message)
                case .success(let request):
                    body = Data()
                    let transfer = request.headers.tokens("Transfer-Encoding")
                    let expects = request.headers["Expect"]?.lowercased() == "100-continue"
                    if !transfer.isEmpty {
                        guard transfer.last == "chunked" else {
                            return fail(501, "Unsupported Transfer-Encoding")
                        }
                        if request.headers.contains("Content-Length") {
                            return fail(400, "Both Content-Length and Transfer-Encoding present")
                        }
                        state = .chunkSize(head: request)
                        if expects && buffer.isEmpty { return .expectContinue }
                        continue
                    }
                    let lengths = Set(request.headers.values("Content-Length").map {
                        $0.trimmingCharacters(in: .whitespaces)
                    })
                    if lengths.count > 1 { return fail(400, "Conflicting Content-Length") }
                    if let raw = lengths.first {
                        guard let length = Int(raw), length >= 0, raw.allSatisfy(\.isNumber) else {
                            return fail(400, "Invalid Content-Length")
                        }
                        if length > limits.maxBodyBytes { return fail(413, "Request body too large") }
                        if length == 0 { return finish(request) }
                        state = .fixedBody(head: request, remaining: length)
                        if expects && buffer.isEmpty { return .expectContinue }
                        continue
                    }
                    return finish(request)
                }

            case .fixedBody(let head, let remaining):
                if buffer.isEmpty { return .needMoreData }
                let take = min(remaining, buffer.count)
                body.append(buffer.prefix(take))
                buffer.removeFirst(take)
                if take == remaining { return finish(head) }
                state = .fixedBody(head: head, remaining: remaining - take)
                return .needMoreData

            case .chunkSize(let head):
                guard let lineEnd = buffer.range(of: Data("\r\n".utf8)) else {
                    if buffer.count > 1024 { return fail(400, "Invalid chunk size line") }
                    return .needMoreData
                }
                let line = String(decoding: buffer[buffer.startIndex..<lineEnd.lowerBound], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex..<lineEnd.upperBound)
                let sizeText = line.split(separator: ";", maxSplits: 1).first.map {
                    $0.trimmingCharacters(in: .whitespaces)
                } ?? ""
                guard !sizeText.isEmpty, sizeText.count <= 8, let size = Int(sizeText, radix: 16) else {
                    return fail(400, "Invalid chunk size")
                }
                if size == 0 {
                    state = .trailers(head: head)
                } else {
                    if body.count + size > limits.maxBodyBytes { return fail(413, "Request body too large") }
                    state = .chunkData(head: head, remaining: size)
                }

            case .chunkData(let head, let remaining):
                if buffer.isEmpty { return .needMoreData }
                let take = min(remaining, buffer.count)
                body.append(buffer.prefix(take))
                buffer.removeFirst(take)
                state = take == remaining
                    ? .chunkDataEnd(head: head, remaining: 0)
                    : .chunkData(head: head, remaining: remaining - take)

            case .chunkDataEnd(let head, _):
                if buffer.count < 2 { return .needMoreData }
                guard buffer.prefix(2) == Data("\r\n".utf8) else { return fail(400, "Missing chunk terminator") }
                buffer.removeFirst(2)
                state = .chunkSize(head: head)

            case .trailers(var head):
                guard let lineEnd = buffer.range(of: Data("\r\n".utf8)) else {
                    if buffer.count > limits.maxHeaderBytes { return fail(431, "Trailers too large") }
                    return .needMoreData
                }
                let isEmptyLine = lineEnd.lowerBound == buffer.startIndex
                buffer.removeSubrange(buffer.startIndex..<lineEnd.upperBound)
                if isEmptyLine {
                    // Normalize: the body is now fully decoded.
                    head.headers.remove("Transfer-Encoding")
                    head.headers["Content-Length"] = String(body.count)
                    return finish(head)
                }
                state = .trailers(head: head) // Trailers are ignored.
            }
        }
    }

    // MARK: - Private

    private enum HeadResult {
        case success(HTTPRequest)
        case failure(Int, String)
    }

    private func parseHead(_ data: Data) -> HeadResult {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return .failure(400, "Undecodable header")
        }
        var lines = text.components(separatedBy: "\r\n")
        // Tolerate leading empty lines (RFC 9112 §2.2).
        while lines.first == "" { lines.removeFirst() }
        guard let requestLine = lines.first else { return .failure(400, "Empty request") }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return .failure(400, "Malformed request line") }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])

        guard !method.isEmpty, method.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-") }) else {
            return .failure(400, "Invalid method")
        }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else {
            return .failure(505, "Unsupported HTTP version")
        }
        guard target.hasPrefix("/") || target == "*" else {
            return .failure(400, "Only origin-form request targets are supported")
        }
        if target.utf8.count > 8 * 1024 { return .failure(414, "URI too long") }

        var headers = HTTPHeaders()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .failure(400, "Malformed header line") }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else {
                return .failure(400, "Invalid header name")
            }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.add(name, value)
            if headers.fields.count > limits.maxHeaderCount { return .failure(431, "Too many headers") }
        }
        if version == "HTTP/1.1" && headers.values("Host").count != 1 {
            return .failure(400, "HTTP/1.1 requires exactly one Host header")
        }
        return .success(HTTPRequest(method: method, target: target, version: version, headers: headers))
    }

    private mutating func finish(_ head: HTTPRequest) -> Event {
        var request = head
        request.body = body
        body = Data()
        state = .head
        return .request(HTTPRequestBox(request: request))
    }

    private mutating func fail(_ status: Int, _ message: String) -> Event {
        state = .failed
        buffer = Data()
        return .failure(status: status, message: message)
    }
}
