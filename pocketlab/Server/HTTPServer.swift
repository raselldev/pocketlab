import Foundation
import Network
import os
@preconcurrency import Security

/// Handles one parsed request and returns a response.
typealias HTTPHandler = @Sendable (HTTPRequest) async -> HTTPResponse

nonisolated struct ServerConfiguration: Sendable {
    var port: UInt16
    var maxConnections = 32
    var idleTimeout: TimeInterval = 15
    var headerTimeout: TimeInterval = 10
    var limits = HTTPParserLimits()
    /// Bonjour service type to advertise, e.g. `_pocket._tcp`.
    var bonjourType: String?
    var bonjourName: String?
    /// When set, the listener terminates TLS (1.2+) with this identity.
    var tlsIdentity: SecIdentity?
}

/// One completed request, reported to observers for access logging.
nonisolated struct AccessLogEntry: Sendable, Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var port: UInt16
    var remote: String
    var method: String
    var host: String
    var path: String
    var status: Int
    var bytes: UInt64
    var durationMs: Double
}

/// Minimal HTTP/1.1 server built on Network.framework.
///
/// All connection state lives on `queue`; request handlers run as async tasks.
nonisolated final class HTTPServer: @unchecked Sendable {
    enum State: Sendable, Equatable {
        case stopped
        case starting
        case ready
        case failed(String)
    }

    let configuration: ServerConfiguration
    private let handler: HTTPHandler
    private let queue: DispatchQueue
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: HTTPConnection] = [:]
    private let logger = Logger(subsystem: "pocketlab", category: "HTTPServer")

    /// Effective connection limit; can be lowered at runtime (thermal protection).
    private var connectionLimit: Int
    /// When true, new connections are rejected with 503.
    private var rejectingNewConnections = false
    /// Remaining attempts to bind a port that is still in use. A listener that was just
    /// cancelled releases its port asynchronously, so a quick restart can collide with it.
    private var bindRetries = 0
    private var isStarted = false
    private static let maxBindRetries = 10
    private static let bindRetryDelay = DispatchTimeInterval.milliseconds(200)

    var onStateChange: (@Sendable (State) -> Void)?
    var onAccess: (@Sendable (AccessLogEntry) -> Void)?

    init(configuration: ServerConfiguration, handler: @escaping HTTPHandler) {
        self.configuration = configuration
        self.handler = handler
        self.connectionLimit = configuration.maxConnections
        self.queue = DispatchQueue(label: "pocketlab.http.\(configuration.port)")
    }

    func start() {
        queue.async { [self] in
            guard !isStarted else { return }
            isStarted = true
            bindRetries = Self.maxBindRetries
            onStateChange?(.starting)
            listen()
        }
    }

    /// Creates the listener. Runs on `queue`.
    private func listen() {
        do {
            let parameters: NWParameters
            if let identity = configuration.tlsIdentity, let secIdentity = sec_identity_create(identity) {
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            } else {
                parameters = NWParameters.tcp
            }
            parameters.allowLocalEndpointReuse = true
            guard let port = NWEndpoint.Port(rawValue: configuration.port) else {
                fail("Invalid port")
                return
            }
            let listener = try NWListener(using: parameters, on: port)
            if let type = configuration.bonjourType {
                listener.service = NWListener.Service(name: configuration.bonjourName, type: type)
            }
            listener.stateUpdateHandler = { [weak self] state in
                self?.listenerStateChanged(state)
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            fail(error.localizedDescription)
        }
    }

    func stop() {
        queue.async { [self] in
            isStarted = false
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.close() }
            connections.removeAll()
            onStateChange?(.stopped)
        }
    }

    /// Adjust admission control at runtime.
    func setAdmission(limit: Int, rejectAll: Bool) {
        queue.async { [self] in
            connectionLimit = max(1, min(limit, configuration.maxConnections))
            rejectingNewConnections = rejectAll
        }
    }

    func activeConnectionCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.connections.count) }
        }
    }

    // MARK: - Private (on queue)

    private func listenerStateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            logger.info("Listening on port \(self.configuration.port)")
            onStateChange?(.ready)
        case .failed(let error):
            listener?.cancel()
            listener = nil
            guard case .posix(.EADDRINUSE) = error else {
                fail(error.localizedDescription)
                return
            }
            guard bindRetries > 0 else {
                fail("Port \(configuration.port) is already in use by another app.")
                return
            }
            bindRetries -= 1
            queue.asyncAfter(deadline: .now() + Self.bindRetryDelay) { [weak self] in
                guard let self, self.isStarted, self.listener == nil else { return }
                self.listen()
            }
        case .waiting(let error):
            onStateChange?(.failed("Waiting: \(error.localizedDescription)"))
        case .cancelled:
            break
        default:
            break
        }
    }

    private func fail(_ message: String) {
        logger.error("Listener failed: \(message)")
        isStarted = false
        onStateChange?(.failed(message))
    }

    private func accept(_ nwConnection: NWConnection) {
        let reject = rejectingNewConnections || connections.count >= connectionLimit
        let connection = HTTPConnection(
            connection: nwConnection,
            queue: queue,
            configuration: configuration,
            handler: handler,
            onAccess: onAccess
        )
        let id = ObjectIdentifier(connection)
        connection.onClose = { [weak self] in
            self?.connections.removeValue(forKey: id)
        }
        connections[id] = connection
        connection.start(rejectWith503: reject)
    }
}
