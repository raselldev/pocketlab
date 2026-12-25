import CryptoKit
import Foundation
import JavaScriptCore
import os

/// Limits applied to each JS function instance.
nonisolated struct FunctionLimits: Sendable {
    var executionTimeout: TimeInterval = 10
    var maxResponseBytes = 5 * 1024 * 1024
    var maxFetchResponseBytes = 10 * 1024 * 1024
    var maxConcurrentFetches = 50
    var fetchTimeout: TimeInterval = 30
}

/// One warm JavaScriptCore context running a project's function bundle.
///
/// All JavaScript runs on `queue`. Requests are multiplexed: many may be in flight at once,
/// each resolved when JS calls `__native.respond` / `__native.fail`.
nonisolated final class JSWorker: @unchecked Sendable {
    enum LoadError: Error, CustomStringConvertible {
        case unreadable(String)
        case evaluation(String)
        case noHandler

        var description: String {
            switch self {
            case .unreadable(let s): return "Cannot read function entry: \(s)"
            case .evaluation(let s): return "Function failed to load: \(s)"
            case .noHandler: return "Function must `export default { fetch(request, env) { … } }`"
            }
        }
    }

    let project: String
    /// Identifies the code + environment this worker was built from.
    let key: String
    let createdAt = Date()

    private let queue: DispatchQueue
    private let logs: LogStore
    private let limits: FunctionLimits
    private let blockPrivateNetwork: Bool
    private let session: URLSession
    private let sessionDelegate: FetchSessionDelegate

    // Accessed only on `queue`.
    private var context: JSContext!
    private var dispatchFn: JSValue!
    private var fireTimerFn: JSValue!
    private var fetchDoneFn: JSValue!
    private var fetchTasks: [Int: URLSessionDataTask] = [:]

    // Guarded by `lock` (touched from timeout timers while JS may be blocked).
    private let lock = NSLock()
    private var pending: [Int: CheckedContinuation<HTTPResponse, Never>] = [:]
    private var nextID = 0
    private var busySince: Date?
    private var poisoned = false
    private var disposed = false

    /// True when JS has been stuck (e.g. an infinite loop) past the execution timeout.
    /// A poisoned worker is discarded and replaced; its thread cannot be reclaimed.
    var isPoisoned: Bool { lock.withLock { poisoned } }

    private init(project: String, key: String, logs: LogStore, limits: FunctionLimits, blockPrivateNetwork: Bool) {
        self.project = project
        self.key = key
        self.logs = logs
        self.limits = limits
        self.blockPrivateNetwork = blockPrivateNetwork
        self.queue = DispatchQueue(label: "pocketlab.js.\(project)", qos: .userInitiated)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limits.fetchTimeout
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        self.sessionDelegate = FetchSessionDelegate()
        self.session = URLSession(configuration: configuration, delegate: sessionDelegate, delegateQueue: nil)
    }

    /// Loads `source` into a fresh context. Runs the module top-level once.
    static func make(project: String, key: String, source: String, env: [String: String],
                     logs: LogStore, limits: FunctionLimits, blockPrivateNetwork: Bool) async throws -> JSWorker {
        let worker = JSWorker(project: project, key: key, logs: logs, limits: limits, blockPrivateNetwork: blockPrivateNetwork)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            worker.queue.async {
                do {
                    try worker.load(source: source, env: env)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return worker
    }

    func dispose() {
        let waiting: [CheckedContinuation<HTTPResponse, Never>] = lock.withLock {
            disposed = true
            defer { pending.removeAll() }
            return Array(pending.values)
        }
        for continuation in waiting { continuation.resume(returning: .error(503, "Function instance was recycled")) }
        queue.async { [self] in
            for task in fetchTasks.values { task.cancel() }
            fetchTasks.removeAll()
            session.invalidateAndCancel()
            context = nil
            dispatchFn = nil
            fireTimerFn = nil
            fetchDoneFn = nil
        }
    }

    /// Runs one request through the function.
    func handle(method: String, url: String, headers: [[String]], body: Data) async -> HTTPResponse {
        await withCheckedContinuation { (continuation: CheckedContinuation<HTTPResponse, Never>) in
            let id: Int? = lock.withLock {
                guard !disposed else { return nil }
                nextID += 1
                pending[nextID] = continuation
                return nextID
            }
            guard let id else {
                continuation.resume(returning: .error(503, "Function instance was recycled"))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limits.executionTimeout) { [weak self] in
                self?.timeout(id)
            }
            queue.async { [self] in
                guard let dispatchFn else { return }
                enterJS {
                    let bytes = body.isEmpty ? JSValue(nullIn: context)! : JSBridge.makeBytes(body, in: context)
                    dispatchFn.call(withArguments: [id, method, url, headers, bytes])
                }
            }
        }
    }

    // MARK: - Loading (on queue)

    private func load(source: String, env: [String: String]) throws {
        let vm = JSVirtualMachine()
        guard let context = JSContext(virtualMachine: vm) else { throw LoadError.evaluation("could not create JSContext") }
        context.name = "pocket:\(project)"
        self.context = context

        var loadError: String?
        context.exceptionHandler = { [weak self] _, exception in
            let message = JSBridge.describe(exception)
            loadError = message
            if let self { self.logs.log(project: self.project, level: "error", "Uncaught: \(message)") }
        }

        context.setObject(makeNative(context), forKeyedSubscript: "__native" as NSString)
        context.evaluateScript(JSPrelude.source, withSourceURL: URL(string: "pocket://prelude.js"))
        if let loadError { throw LoadError.evaluation("prelude: \(loadError)") }

        context.objectForKeyedSubscript("__pocket_setEnv")?.call(withArguments: [env])
        loadError = nil
        context.evaluateScript(JSModuleTransform.transform(source), withSourceURL: URL(string: "pocket://\(project)/index.js"))
        if let loadError { throw LoadError.evaluation(loadError) }

        guard context.objectForKeyedSubscript("__pocket_setHandler")?.call(withArguments: []).toBool() == true else {
            throw LoadError.noHandler
        }
        dispatchFn = context.objectForKeyedSubscript("__pocket_dispatch")
        fireTimerFn = context.objectForKeyedSubscript("__pocket_fireTimer")
        fetchDoneFn = context.objectForKeyedSubscript("__pocket_fetchDone")
    }

    /// Marks JS as running so a stuck script can be detected from the timeout timer.
    private func enterJS(_ body: () -> Void) {
        lock.withLock { busySince = Date() }
        body()
        lock.withLock { busySince = nil }
    }

    // MARK: - Completion

    private func complete(_ id: Int, _ response: HTTPResponse) {
        let continuation = lock.withLock { pending.removeValue(forKey: id) }
        continuation?.resume(returning: response)
    }

    private func timeout(_ id: Int) {
        let (continuation, stuck): (CheckedContinuation<HTTPResponse, Never>?, Bool) = lock.withLock {
            let continuation = pending.removeValue(forKey: id)
            if let busySince, Date().timeIntervalSince(busySince) >= limits.executionTimeout {
                poisoned = true
            }
            return (continuation, poisoned)
        }
        guard let continuation else { return }
        logs.log(project: project, level: "error",
                 stuck ? "Function blocked the event loop for more than \(Int(limits.executionTimeout))s; instance discarded"
                       : "Function did not respond within \(Int(limits.executionTimeout))s")
        continuation.resume(returning: .error(504, "Function timed out"))
    }

    // MARK: - Native bridge (called on queue, from JS)

    private func makeNative(_ context: JSContext) -> JSValue {
        let native = JSValue(newObjectIn: context)!

        let log: @convention(block) (String, String) -> Void = { [weak self] level, message in
            guard let self else { return }
            self.logs.log(project: self.project, level: level, message)
        }
        let schedule: @convention(block) (Int, Double) -> Void = { [weak self] id, ms in
            self?.queue.asyncAfter(deadline: .now() + max(0, ms) / 1000) { [weak self] in
                guard let self, let fire = self.fireTimerFn else { return }
                self.enterJS { fire.call(withArguments: [id]) }
            }
        }
        let utf8Encode: @convention(block) (String) -> JSValue = { string in
            JSBridge.makeBytes(Data(string.utf8), in: JSContext.current())
        }
        let utf8Decode: @convention(block) (JSValue) -> String = { value in
            guard let data = JSBridge.bytes(from: value) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        let btoa: @convention(block) (String) -> JSValue = { string in
            let context = JSContext.current()!
            guard string.unicodeScalars.allSatisfy({ $0.value <= 0xFF }) else {
                context.exception = JSValue(newErrorFromMessage: "btoa: string contains characters outside of Latin1", in: context)
                return JSValue(undefinedIn: context)
            }
            let bytes = Data(string.unicodeScalars.map { UInt8($0.value) })
            return JSValue(object: bytes.base64EncodedString(), in: context)
        }
        let atob: @convention(block) (String) -> JSValue = { string in
            let context = JSContext.current()!
            var cleaned = string.filter { !$0.isWhitespace }
            while cleaned.count % 4 != 0 { cleaned += "=" }
            guard let data = Data(base64Encoded: cleaned) else {
                context.exception = JSValue(newErrorFromMessage: "atob: invalid base64", in: context)
                return JSValue(undefinedIn: context)
            }
            let latin1 = String(String.UnicodeScalarView(data.map { Unicode.Scalar($0) }))
            return JSValue(object: latin1, in: context)
        }
        let randomUUID: @convention(block) () -> String = { UUID().uuidString.lowercased() }
        let randomBytes: @convention(block) (Int) -> JSValue = { count in
            var data = Data(count: max(0, min(count, 65536)))
            if !data.isEmpty {
                _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
            }
            return JSBridge.makeBytes(data, in: JSContext.current())
        }
        let digest: @convention(block) (String, JSValue) -> JSValue = { algorithm, value in
            let context = JSContext.current()!
            let data = JSBridge.bytes(from: value) ?? Data()
            let output: Data
            switch algorithm {
            case "SHA-1": output = Data(Insecure.SHA1.hash(data: data))
            case "SHA-256": output = Data(SHA256.hash(data: data))
            case "SHA-384": output = Data(SHA384.hash(data: data))
            case "SHA-512": output = Data(SHA512.hash(data: data))
            default:
                context.exception = JSValue(newErrorFromMessage: "Unsupported digest algorithm \(algorithm)", in: context)
                return JSValue(undefinedIn: context)
            }
            return JSBridge.makeBytes(output, in: context)
        }
        let parseURL: @convention(block) (String, JSValue) -> JSValue = { input, base in
            let context = JSContext.current()!
            guard let parts = JSBridge.parseURL(input, base: base.isString ? base.toString() : nil) else {
                return JSValue(nullIn: context)
            }
            return JSValue(object: parts, in: context)
        }
        let fetch: @convention(block) (Int, String, String, JSValue, JSValue, String) -> Void = { [weak self] id, url, method, headers, body, redirect in
            self?.startFetch(id: id, url: url, method: method,
                             headers: (headers.toArray() as? [[Any]]) ?? [],
                             body: JSBridge.bytes(from: body), redirect: redirect)
        }
        let cancelFetch: @convention(block) (Int) -> Void = { [weak self] id in
            self?.fetchTasks.removeValue(forKey: id)?.cancel()
        }
        let respond: @convention(block) (Int, Int, JSValue, JSValue) -> Void = { [weak self] id, status, headers, body in
            guard let self else { return }
            self.complete(id, self.makeResponse(status: status, headers: (headers.toArray() as? [[Any]]) ?? [], body: JSBridge.bytes(from: body)))
        }
        let fail: @convention(block) (Int, String) -> Void = { [weak self] id, message in
            guard let self else { return }
            self.logs.log(project: self.project, level: "error", message)
            let firstLine = message.split(separator: "\n").first.map(String.init) ?? "Function error"
            self.complete(id, .json(500, ["error": "Function threw an exception", "message": firstLine]))
        }

        let entries: [(String, Any)] = [
            ("log", log), ("schedule", schedule), ("utf8Encode", utf8Encode), ("utf8Decode", utf8Decode),
            ("btoa", btoa), ("atob", atob), ("randomUUID", randomUUID), ("randomBytes", randomBytes),
            ("digest", digest), ("parseURL", parseURL), ("fetch", fetch), ("cancelFetch", cancelFetch),
            ("respond", respond), ("fail", fail),
        ]
        for (name, block) in entries {
            native.setObject(block, forKeyedSubscript: name as NSString)
        }
        return native
    }

    private func makeResponse(status: Int, headers: [[Any]], body: Data?) -> HTTPResponse {
        guard (200...599).contains(status) else {
            return .error(500, "Function returned invalid status \(status)")
        }
        if let body, body.count > limits.maxResponseBytes {
            return .error(500, "Function response exceeds \(limits.maxResponseBytes / 1_048_576) MB")
        }
        var result = HTTPHeaders()
        let hopByHop: Set<String> = ["connection", "keep-alive", "transfer-encoding", "content-length", "upgrade", "te", "trailer"]
        for pair in headers where pair.count == 2 {
            guard let name = pair[0] as? String, let value = pair[1] as? String, !hopByHop.contains(name.lowercased()) else { continue }
            result.add(name, value)
        }
        return HTTPResponse(status: status, headers: result, body: .data(body ?? Data()))
    }

    // MARK: - fetch (on queue)

    private func startFetch(id: Int, url urlString: String, method: String, headers: [[Any]], body: Data?, redirect: String) {
        func finish(error: String?, status: Int = 0, statusText: String = "", headers: [[String]] = [],
                    body: Data = Data(), finalURL: String = "", redirected: Bool = false) {
            queue.async { [weak self] in
                guard let self, let done = self.fetchDoneFn, let context = self.context else { return }
                self.fetchTasks.removeValue(forKey: id)
                self.enterJS {
                    done.call(withArguments: [id, error ?? NSNull(), status, statusText, headers,
                                              JSBridge.makeBytes(body, in: context), finalURL, redirected])
                }
            }
        }

        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host else {
            finish(error: "only absolute http(s) URLs are supported: \(urlString)")
            return
        }
        guard fetchTasks.count < limits.maxConcurrentFetches else {
            finish(error: "too many concurrent fetches (max \(limits.maxConcurrentFetches))")
            return
        }
        if blockPrivateNetwork && NetworkGuard.resolvesToPrivateAddress(host) {
            finish(error: "requests to private network addresses are blocked")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        for pair in headers where pair.count == 2 {
            guard let name = pair[0] as? String, let value = pair[1] as? String else { continue }
            // URLSession manages these itself.
            if ["host", "connection", "content-length", "transfer-encoding", "keep-alive"].contains(name.lowercased()) { continue }
            request.addValue(value, forHTTPHeaderField: name)
        }
        if let body, !body.isEmpty { request.httpBody = body }

        let maxBytes = limits.maxFetchResponseBytes
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                if (error as? URLError)?.code == .cancelled { return }
                finish(error: error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                finish(error: "non-HTTP response")
                return
            }
            let data = data ?? Data()
            if data.count > maxBytes {
                finish(error: "response larger than \(maxBytes / 1_048_576) MB")
                return
            }
            var pairs: [[String]] = []
            for (key, value) in http.allHeaderFields {
                pairs.append([String(describing: key).lowercased(), String(describing: value)])
            }
            let final = http.url?.absoluteString ?? urlString
            finish(error: nil, status: http.statusCode,
                   statusText: HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                   headers: pairs, body: data, finalURL: final, redirected: final != urlString)
        }
        task.taskDescription = redirect
        fetchTasks[id] = task
        task.resume()
    }
}

/// Implements `redirect: "manual" | "error"` for fetch.
nonisolated private final class FetchSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        switch task.taskDescription {
        case "manual":
            completionHandler(nil) // Deliver the 3xx response itself.
        case "error":
            task.cancel()
            completionHandler(nil)
        default:
            completionHandler(request)
        }
    }
}

/// Converts between Swift values and JavaScriptCore objects.
nonisolated enum JSBridge {
    /// Creates a `Uint8Array` holding a copy of `data`.
    static func makeBytes(_ data: Data, in context: JSContext?) -> JSValue {
        guard let context else { fatalError("JSBridge used outside of a JSContext") }
        let ctx = context.jsGlobalContextRef
        var exception: JSValueRef?
        guard let object = JSObjectMakeTypedArray(ctx, kJSTypedArrayTypeUint8Array, data.count, &exception) else {
            return JSValue(undefinedIn: context)
        }
        if !data.isEmpty, let pointer = JSObjectGetTypedArrayBytesPtr(ctx, object, &exception) {
            data.copyBytes(to: pointer.assumingMemoryBound(to: UInt8.self), count: data.count)
        }
        return JSValue(jsValueRef: object, in: context)
    }

    /// Copies the bytes of a typed array or ArrayBuffer. The prelude guarantees views start at offset 0.
    static func bytes(from value: JSValue) -> Data? {
        guard value.isObject, let context = value.context else { return nil }
        let ctx = context.jsGlobalContextRef
        var exception: JSValueRef?
        guard let object = JSValueToObject(ctx, value.jsValueRef, &exception) else { return nil }
        let type = JSValueGetTypedArrayType(ctx, value.jsValueRef, &exception)
        switch type {
        case kJSTypedArrayTypeNone:
            return nil
        case kJSTypedArrayTypeArrayBuffer:
            let length = JSObjectGetArrayBufferByteLength(ctx, object, &exception)
            guard length > 0, let pointer = JSObjectGetArrayBufferBytesPtr(ctx, object, &exception) else { return Data() }
            return Data(bytes: pointer, count: length)
        default:
            let length = JSObjectGetTypedArrayByteLength(ctx, object, &exception)
            let offset = JSObjectGetTypedArrayByteOffset(ctx, object, &exception)
            guard length > 0, offset == 0, let pointer = JSObjectGetTypedArrayBytesPtr(ctx, object, &exception) else {
                return Data()
            }
            return Data(bytes: pointer, count: length)
        }
    }

    static func describe(_ exception: JSValue?) -> String {
        guard let exception else { return "unknown error" }
        var text = exception.toString() ?? "unknown error"
        if let line = exception.objectForKeyedSubscript("line"), line.isNumber {
            text += " (line \(line.toInt32()))"
        }
        if let stack = exception.objectForKeyedSubscript("stack"), stack.isString, let s = stack.toString(), !s.isEmpty {
            text += "\n" + s
        }
        return text
    }

    /// WHATWG-ish URL parse returning the component dictionary used by the JS `URL` class.
    static func parseURL(_ input: String, base: String?) -> [String: String]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL?
        if let base {
            guard let baseURL = URL(string: base), baseURL.scheme != nil else { return nil }
            url = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        } else {
            url = URL(string: trimmed)
        }
        guard let url, let scheme = url.scheme?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        if ["http", "https", "ws", "wss", "ftp"].contains(scheme) && (components.host ?? "").isEmpty { return nil }
        let defaultPorts = ["http": 80, "https": 443, "ws": 80, "wss": 443, "ftp": 21]
        var port = components.port.map(String.init) ?? ""
        if let p = components.port, defaultPorts[scheme] == p { port = "" }
        var path = components.percentEncodedPath
        if path.isEmpty && defaultPorts[scheme] != nil { path = "/" }
        let query = components.percentEncodedQuery.map { $0.isEmpty ? "" : "?" + $0 } ?? ""
        let fragment = components.percentEncodedFragment.map { $0.isEmpty ? "" : "#" + $0 } ?? ""
        return [
            "protocol": scheme + ":",
            "username": components.percentEncodedUser ?? "",
            "password": components.percentEncodedPassword ?? "",
            "hostname": (components.host ?? "").lowercased(),
            "port": port,
            "pathname": path,
            "search": query,
            "hash": fragment,
        ]
    }
}

/// Rewrites bundled ES module syntax so the bundle can run as a classic script.
///
/// Supported shapes (what esbuild/rollup emit for a single-file bundle):
/// - `export default <expr>`
/// - `export { name as default, other }`
/// - `export const/let/var/function/class/async function …` (the `export` keyword is dropped)
/// CommonJS (`module.exports = …`) and `addEventListener("fetch", …)` need no rewriting.
nonisolated enum JSModuleTransform {
    static func transform(_ source: String) -> String {
        var output = source
        // export { a as default, b }
        if let regex = try? NSRegularExpression(pattern: #"(?m)^\s*export\s*\{([^}]*)\}\s*;?"#) {
            let ns = output as NSString
            var result = ""
            var last = 0
            for match in regex.matches(in: output, range: NSRange(location: 0, length: ns.length)) {
                result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                let inner = ns.substring(with: match.range(at: 1))
                var replacement = ""
                for item in inner.split(separator: ",") {
                    let parts = item.split(whereSeparator: \.isWhitespace)
                    if parts.count == 3, parts[1] == "as", parts[2] == "default" {
                        replacement += "globalThis.__pocket_default = \(parts[0]);"
                    } else if parts.count == 1, parts[0] == "default" {
                        continue
                    }
                }
                result += replacement
                last = match.range.location + match.range.length
            }
            result += ns.substring(from: last)
            output = result
        }
        // export default …
        output = output.replacingOccurrences(
            of: #"(?m)^(\s*)export\s+default\s+"#, with: "$1globalThis.__pocket_default = ", options: .regularExpression)
        // export const/let/var/function/class/async
        output = output.replacingOccurrences(
            of: #"(?m)^(\s*)export\s+(?=(const|let|var|function|class|async)\b)"#, with: "$1", options: .regularExpression)
        // `globalThis.__pocket_default = function name() {}` / `class Name {}` stays valid as an expression.
        return output
    }
}

/// SSRF protection helpers.
nonisolated enum NetworkGuard {
    /// Resolves `host` and returns true if any address is loopback, private, link-local or unspecified.
    static func resolvesToPrivateAddress(_ host: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return true }
        defer { freeaddrinfo(first) }
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let info = pointer {
            if let address = info.pointee.ai_addr, isPrivate(address) { return true }
            pointer = info.pointee.ai_next
        }
        return false
    }

    static func isPrivate(_ address: UnsafePointer<sockaddr>) -> Bool {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                let ip = UInt32(bigEndian: sin.pointee.sin_addr.s_addr)
                let a = ip >> 24, b = (ip >> 16) & 0xFF
                return a == 10 || a == 127 || a == 0
                    || (a == 172 && (16...31).contains(b))
                    || (a == 192 && b == 168)
                    || (a == 169 && b == 254)
                    || (a == 100 && (64...127).contains(b))
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                let bytes = withUnsafeBytes(of: sin6.pointee.sin6_addr) { Array($0) }
                let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
                let isUnspecified = bytes.allSatisfy { $0 == 0 }
                let isULA = (bytes[0] & 0xFE) == 0xFC
                let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
                let isMapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
                if isMapped {
                    let a = bytes[12], b = bytes[13]
                    return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
                }
                return isLoopback || isUnspecified || isULA || isLinkLocal
            }
        default:
            return true
        }
    }
}
