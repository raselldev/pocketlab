import Foundation
import os

/// Outbound WebSocket to a relay server (see `relay/` in the repo) so the iPhone can serve
/// public traffic without port forwarding.
///
/// Protocol (JSON text frames):
/// - relay → phone: `{"id","method","target","headers":[[k,v]],"body":"<base64>"}`
/// - phone → relay: `{"id","status","headers":[[k,v]],"body":"<base64>"}`
nonisolated final class TunnelClient: NSObject, @unchecked Sendable, URLSessionWebSocketDelegate {
    enum State: Equatable, Sendable {
        case disabled
        case connecting
        case connected
        case failed(String)
    }

    nonisolated struct Config: Codable, Equatable, Sendable {
        /// e.g. `wss://relay.example.com/_pocket/connect`
        var url: String
        var enabled: Bool
    }

    private struct Frame: Codable {
        var id: String
        var method: String?
        var target: String?
        var headers: [[String]]?
        var body: String?
        var status: Int?
    }

    private let handler: HTTPHandler
    private let keychain: KeychainStore
    private let configURL: URL
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var config: Config?
    private var attempt = 0
    private var running = false
    private let logger = Logger(subsystem: "pocketlab", category: "Tunnel")
    static let maxBodyBytes = 10 * 1024 * 1024

    var onStateChange: (@Sendable (State) -> Void)?

    init(root: URL, handler: @escaping HTTPHandler, keychain: KeychainStore = KeychainStore(service: "dev.pocketlab.tunnel")) {
        self.handler = handler
        self.keychain = keychain
        self.configURL = root.appendingPathComponent("tunnel.json")
        self.config = try? JSONDecoder().decode(Config.self, from: Data(contentsOf: configURL))
        super.init()
    }

    var currentConfig: Config? { lock.withLock { config } }
    var hasSecret: Bool { keychain.get("secret") != nil }

    func configure(url: String, secret: String?, enabled: Bool) {
        let config = Config(url: url, enabled: enabled)
        lock.withLock { self.config = config }
        if let secret { if secret.isEmpty { keychain.delete("secret") } else { keychain.setString(secret, for: "secret") } }
        try? JSONEncoder().encode(config).write(to: configURL, options: .atomic)
        stop()
        if enabled { start() }
    }

    func start() {
        let (config, shouldStart): (Config?, Bool) = lock.withLock {
            guard !running, let config, config.enabled else { return (nil, false) }
            running = true
            return (config, true)
        }
        guard shouldStart, let config else {
            if currentConfig?.enabled != true { onStateChange?(.disabled) }
            return
        }
        connect(config)
    }

    func stop() {
        lock.withLock {
            running = false
            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            session?.invalidateAndCancel()
            session = nil
        }
        onStateChange?(.disabled)
    }

    // MARK: - Connection

    private func connect(_ config: Config) {
        guard let url = URL(string: config.url), ["ws", "wss"].contains(url.scheme?.lowercased() ?? "") else {
            onStateChange?(.failed("Relay URL must start with ws:// or wss://"))
            return
        }
        onStateChange?(.connecting)
        var request = URLRequest(url: url)
        if let secret = keychain.getString("secret") {
            request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maxBodyBytes * 2
        lock.withLock {
            self.session = session
            self.task = task
        }
        task.resume()
        receive(on: task)
    }

    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.attempt = 0
                let data: Data?
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let bytes): data = bytes
                @unknown default: data = nil
                }
                if let data { Task { await self.serve(data, on: task) } }
                self.receive(on: task)
            case .failure(let error):
                self.reconnect(after: error)
            }
        }
    }

    private func reconnect(after error: Error) {
        let (shouldRetry, config, delay): (Bool, Config?, Double) = lock.withLock {
            guard running else { return (false, nil, 0) }
            attempt += 1
            task = nil
            session?.finishTasksAndInvalidate()
            session = nil
            return (true, config, min(60, pow(2, Double(min(attempt, 6)))))
        }
        guard shouldRetry, let config else { return }
        logger.error("Tunnel disconnected: \(error.localizedDescription); retrying in \(delay)s")
        onStateChange?(.failed("Disconnected; retrying in \(Int(delay))s"))
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.lock.withLock({ self.running }) else { return }
            self.connect(config)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        onStateChange?(.connected)
    }

    // MARK: - Request handling

    private func serve(_ data: Data, on task: URLSessionWebSocketTask) async {
        guard let frame = try? JSONDecoder().decode(Frame.self, from: data),
              let method = frame.method, let target = frame.target, target.hasPrefix("/") else { return }
        var request = HTTPRequest(method: method, target: target)
        for pair in frame.headers ?? [] where pair.count == 2 { request.headers.add(pair[0], pair[1]) }
        if request.headers["Host"] == nil { request.headers["Host"] = "tunnel" }
        request.headers["X-Forwarded-Proto"] = "https"
        request.remoteAddress = request.headers["X-Forwarded-For"]?.split(separator: ",").first.map {
            $0.trimmingCharacters(in: .whitespaces)
        } ?? "tunnel"
        if let body = frame.body, let bytes = Data(base64Encoded: body) { request.body = bytes }

        let response = await handler(request)
        let body = await Self.collect(response.body)
        var headers = response.headers.map { [$0.name, $0.value] }
        headers.removeAll { ["content-length", "transfer-encoding", "connection"].contains($0[0].lowercased()) }
        let reply = Frame(id: frame.id, headers: headers, body: body.base64EncodedString(), status: response.status)
        guard let encoded = try? JSONEncoder().encode(reply) else { return }
        try? await task.send(.string(String(decoding: encoded, as: UTF8.self)))
    }

    private static func collect(_ body: HTTPResponse.Body) async -> Data {
        switch body {
        case .data(let data):
            return data
        case .file(let url, let offset, let length):
            guard length <= UInt64(maxBodyBytes), let handle = try? FileHandle(forReadingFrom: url) else { return Data() }
            defer { try? handle.close() }
            try? handle.seek(toOffset: offset)
            return (try? handle.read(upToCount: Int(length))) ?? Data()
        case .stream(let stream):
            var data = Data()
            for await chunk in stream {
                data.append(chunk)
                if data.count > maxBodyBytes { break }
            }
            return data
        }
    }
}
