import Foundation
import Network

/// One client TCP connection. Reads requests (with keep-alive), dispatches them to the
/// handler one at a time, and writes responses. State is confined to `queue`.
nonisolated final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let configuration: ServerConfiguration
    private let handler: HTTPHandler
    private let onAccess: (@Sendable (AccessLogEntry) -> Void)?

    private var parser: HTTPParser
    private var isProcessing = false
    private var isClosed = false
    private var timer: DispatchWorkItem?
    private let remoteAddress: String

    var onClose: (() -> Void)?

    private static let readChunk = 64 * 1024
    private static let fileChunk = 256 * 1024

    init(connection: NWConnection, queue: DispatchQueue, configuration: ServerConfiguration,
         handler: @escaping HTTPHandler, onAccess: (@Sendable (AccessLogEntry) -> Void)?) {
        self.connection = connection
        self.queue = queue
        self.configuration = configuration
        self.handler = handler
        self.onAccess = onAccess
        self.parser = HTTPParser(limits: configuration.limits)
        if case .hostPort(let host, _) = connection.endpoint {
            var text = "\(host)"
            // Strip IPv6 zone / IPv4-mapped prefix for readability.
            if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
            if text.hasPrefix("::ffff:") { text.removeFirst(7) }
            remoteAddress = text
        } else {
            remoteAddress = "unknown"
        }
    }

    func start(rejectWith503: Bool) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)
        if rejectWith503 {
            var response = HTTPResponse.error(503, "Server busy")
            response.headers["Retry-After"] = "5"
            Task { await self.write(response, for: nil, keepAlive: false, started: Date()) }
            return
        }
        resetTimer()
        receive()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        timer?.cancel()
        connection.cancel()
        onClose?()
        onClose = nil
    }

    // MARK: - Reading (on queue)

    private func receive() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.readChunk) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.parser.append(data)
                self.resetTimer()
            }
            if error != nil || (isComplete && (data?.isEmpty ?? true)) {
                // Peer closed. If a request is in flight let it finish writing, then close.
                if !self.isProcessing { self.close() }
                return
            }
            self.process()
        }
    }

    private func process() {
        guard !isClosed, !isProcessing else { return }
        while true {
            switch parser.next() {
            case .needMoreData:
                receive()
                return
            case .expectContinue:
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
            case .failure(let status, let message):
                isProcessing = true
                let response = HTTPResponse.error(status, message)
                Task { await self.write(response, for: nil, keepAlive: false, started: Date()) }
                return
            case .request(let box):
                isProcessing = true
                timer?.cancel()
                var request = box.request
                request.remoteAddress = remoteAddress
                let started = Date()
                let handler = self.handler
                Task {
                    let response = await handler(request)
                    await self.write(response, for: request, keepAlive: request.keepAlive, started: started)
                }
                return
            }
        }
    }

    // MARK: - Writing (off queue; NWConnection.send is thread-safe)

    private func write(_ response: HTTPResponse, for request: HTTPRequest?, keepAlive: Bool, started: Date) async {
        var response = response
        let isHead = request?.method == "HEAD"
        let bodyless = isHead || response.status == 204 || response.status == 304 || response.status < 200
        let keepAlive = keepAlive && response.headers["Connection"]?.lowercased() != "close"

        response.headers["Server"] = "PocketServer"
        response.headers["Connection"] = keepAlive ? "keep-alive" : "close"
        if let length = response.contentLength {
            if response.status != 204 && response.status != 304 {
                response.headers["Content-Length"] = String(length)
            }
            response.headers.remove("Transfer-Encoding")
        } else if !bodyless {
            response.headers["Transfer-Encoding"] = "chunked"
            response.headers.remove("Content-Length")
        }

        var head = "HTTP/1.1 \(response.status) \(HTTPStatus.reason(response.status))\r\n"
        for field in response.headers {
            // Prevent header injection from handler-provided values.
            let name = field.name.filter { $0 != "\r" && $0 != "\n" }
            let value = field.value.filter { $0 != "\r" && $0 != "\n" }
            head += "\(name): \(value)\r\n"
        }
        head += "\r\n"

        var bytesSent: UInt64 = 0
        var ok = true
        if bodyless {
            ok = await send(Data(head.utf8))
        } else {
            switch response.body {
            case .data(let data):
                ok = await send(Data(head.utf8) + data)
                bytesSent = UInt64(data.count)
            case .file(let url, let offset, let length):
                ok = await send(Data(head.utf8))
                if ok, let handle = try? FileHandle(forReadingFrom: url) {
                    defer { try? handle.close() }
                    try? handle.seek(toOffset: offset)
                    var remaining = length
                    while ok && remaining > 0 {
                        let chunk = (try? handle.read(upToCount: Int(min(UInt64(Self.fileChunk), remaining)))) ?? nil
                        guard let chunk, !chunk.isEmpty else { ok = false; break }
                        ok = await send(chunk)
                        remaining -= UInt64(chunk.count)
                        bytesSent += UInt64(chunk.count)
                    }
                } else {
                    ok = false
                }
            case .stream(let stream):
                ok = await send(Data(head.utf8))
                for await chunk in stream where ok && !chunk.isEmpty {
                    var framed = Data(String(chunk.count, radix: 16).utf8)
                    framed.append(Data("\r\n".utf8))
                    framed.append(chunk)
                    framed.append(Data("\r\n".utf8))
                    ok = await send(framed)
                    bytesSent += UInt64(chunk.count)
                }
                if ok { ok = await send(Data("0\r\n\r\n".utf8)) }
            }
        }

        if let request {
            let entry = AccessLogEntry(
                port: configuration.port,
                remote: remoteAddress,
                method: request.method,
                host: request.host ?? "",
                path: request.path,
                status: response.status,
                bytes: bytesSent,
                durationMs: Date().timeIntervalSince(started) * 1000
            )
            onAccess?(entry)
        }

        queue.async { [self] in
            isProcessing = false
            if !ok || !keepAlive {
                // Let the peer read everything before tearing down.
                connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.close()
                })
                return
            }
            resetTimer()
            process()
        }
    }

    private func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }

    // MARK: - Timeouts (on queue)

    private func resetTimer() {
        timer?.cancel()
        guard !isClosed, !isProcessing else { return }
        let timeout = parser.isIdle ? configuration.idleTimeout : configuration.headerTimeout
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isProcessing else { return }
            self.close()
        }
        timer = item
        queue.asyncAfter(deadline: .now() + timeout, execute: item)
    }
}
