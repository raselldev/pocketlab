import Foundation

/// Runs WASI command modules (Rust, Go, C, Zig, …) per request, CGI style:
/// - request body → stdin
/// - method, path, query, headers and project env → environment variables
/// - stdout → CGI response (`Status:`/`Content-Type:` headers, blank line, body)
/// - stderr → function logs
///
/// Outbound HTTP is available through the `pocket.fetch` / `pocket.fetch_read` imports (JSON).
nonisolated final class WasmHost: @unchecked Sendable {
    private let env: EnvStore
    private let logs: LogStore
    private let settings: SettingsStore
    private let limits: FunctionLimits

    private let lock = NSLock()
    private var modules: [String: (key: String, bytes: Data)] = [:]
    /// Interpreting WASM is CPU-heavy; bound concurrency to protect the device.
    private let slots = DispatchSemaphore(value: 2)

    /// ~1e9 wasm instructions (wasm3 gas units are 1/10000 gas; most ops cost 1–3 gas).
    var gasLimit: UInt64 = 20_000_000_000_000
    var memoryLimit: UInt64 = 256 * 1024 * 1024
    var maxModuleBytes = 64 * 1024 * 1024

    init(env: EnvStore, logs: LogStore, settings: SettingsStore, limits: FunctionLimits) {
        self.env = env
        self.logs = logs
        self.settings = settings
        self.limits = limits
    }

    func invalidate(project: String) {
        lock.withLock {
            if project == "*" { modules.removeAll() } else { modules.removeValue(forKey: project) }
        }
    }

    func handle(_ request: HTTPRequest, deployment: ActiveDeployment, url: String, path: String) async -> HTTPResponse {
        let project = deployment.info.project
        let bytes: Data
        do {
            bytes = try module(for: deployment)
        } catch {
            logs.log(project: project, level: "error", "Cannot load WASM module: \(error.localizedDescription)")
            return .error(500, "Cannot load WASM module")
        }

        var environment = env.environment(project: project)
        environment.merge(Self.cgiEnvironment(request, url: url, path: path)) { _, cgi in cgi }
        let input = Invocation(
            project: project,
            wasm: bytes,
            argv: [deployment.manifest.functions?.entry ?? "main.wasm"],
            env: environment.map { "\($0.key)=\($0.value)" }.sorted(),
            stdin: request.body,
            gasLimit: gasLimit,
            memoryLimit: memoryLimit,
            maxOutput: limits.maxResponseBytes + 64 * 1024,
            fetcher: WasmFetcher(blockPrivate: settings.settings.blockPrivateNetworkFetch, limits: limits)
        )

        let started = Date()
        let output = await run(input)
        let elapsed = Int(Date().timeIntervalSince(started) * 1000)

        if !output.stderr.isEmpty {
            for line in String(decoding: output.stderr, as: UTF8.self).split(separator: "\n") {
                logs.log(project: project, level: "error", String(line))
            }
        }
        switch output.status {
        case POCKET_WASM_OK:
            if output.exitCode != 0 {
                logs.log(project: project, level: "error", "Process exited with code \(output.exitCode) after \(elapsed) ms")
                return .error(500, "Function exited with code \(output.exitCode)")
            }
            return Self.parseCGI(output.stdout)
        case POCKET_WASM_OUT_OF_GAS:
            logs.log(project: project, level: "error", "Execution budget exhausted after \(elapsed) ms")
            return .error(504, "Function exceeded its execution budget")
        default:
            logs.log(project: project, level: "error", "WASM error: \(output.error)")
            return .json(500, ["error": "Function failed", "message": output.error])
        }
    }

    // MARK: - Execution

    private struct Invocation: @unchecked Sendable {
        var project: String
        var wasm: Data
        var argv: [String]
        var env: [String]
        var stdin: Data
        var gasLimit: UInt64
        var memoryLimit: UInt64
        var maxOutput: Int
        var fetcher: WasmFetcher
    }

    private struct Output: Sendable {
        var status: PocketWasmStatus
        var exitCode: Int32
        var error: String
        var stdout: Data
        var stderr: Data
    }

    private func run(_ input: Invocation) async -> Output {
        await withCheckedContinuation { continuation in
            // wasm3 recurses on the native stack; give it a dedicated thread with a large one.
            let thread = Thread { [slots] in
                slots.wait()
                defer { slots.signal() }
                continuation.resume(returning: Self.execute(input))
            }
            thread.stackSize = 16 * 1024 * 1024
            thread.name = "pocketlab.wasm.\(input.project)"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    private static func execute(_ input: Invocation) -> Output {
        let argv = input.argv.map { strdup($0) }
        let envp = input.env.map { strdup($0) }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        let fetcherBox = Unmanaged.passRetained(input.fetcher)
        defer { fetcherBox.release() }

        var result = PocketWasmResult()
        input.wasm.withUnsafeBytes { wasm in
            input.stdin.withUnsafeBytes { stdin in
                argv.map { UnsafePointer($0) }.withUnsafeBufferPointer { argvPtr in
                    envp.map { UnsafePointer($0) }.withUnsafeBufferPointer { envPtr in
                        var options = PocketWasmOptions(
                            argv: argvPtr.baseAddress,
                            argc: UInt32(argv.count),
                            envp: envPtr.baseAddress,
                            envc: UInt32(envp.count),
                            stdin_data: stdin.bindMemory(to: UInt8.self).baseAddress,
                            stdin_len: stdin.count,
                            gas_limit: input.gasLimit,
                            memory_limit: input.memoryLimit,
                            max_output: input.maxOutput,
                            fetch: WasmCallbacks.fetch,
                            fetch_userdata: fetcherBox.toOpaque()
                        )
                        pocket_wasm_run(wasm.bindMemory(to: UInt8.self).baseAddress, wasm.count, &options, &result)
                    }
                }
            }
        }
        defer { pocket_wasm_result_free(&result) }
        let error = withUnsafeBytes(of: result.error) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return Output(
            status: result.status,
            exitCode: result.exit_code,
            error: error,
            stdout: result.stdout_data.map { Data(bytes: $0, count: result.stdout_len) } ?? Data(),
            stderr: result.stderr_data.map { Data(bytes: $0, count: result.stderr_len) } ?? Data()
        )
    }

    private func module(for deployment: ActiveDeployment) throws -> Data {
        let project = deployment.info.project
        if let cached = lock.withLock({ modules[project] }), cached.key == deployment.info.id {
            return cached.bytes
        }
        let url = deployment.root.appendingPathComponent(deployment.manifest.functions?.entry ?? "main.wasm")
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= maxModuleBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
        guard data.prefix(4) == Data([0x00, 0x61, 0x73, 0x6D]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        lock.withLock { modules[project] = (deployment.info.id, data) }
        return data
    }

    // MARK: - CGI

    static func cgiEnvironment(_ request: HTTPRequest, url: String, path: String) -> [String: String] {
        var env: [String: String] = [
            "GATEWAY_INTERFACE": "CGI/1.1",
            "SERVER_PROTOCOL": request.version,
            "SERVER_SOFTWARE": "PocketServer",
            "REQUEST_METHOD": request.method,
            "PATH_INFO": path.removingPercentEncoding ?? path,
            "QUERY_STRING": request.queryString,
            "REQUEST_URI": path + (request.queryString.isEmpty ? "" : "?" + request.queryString),
            "REMOTE_ADDR": request.remoteAddress,
            "SERVER_NAME": request.host ?? "localhost",
            "X_FULL_URL": url,
            "CONTENT_LENGTH": String(request.body.count),
        ]
        if let type = request.headers["Content-Type"] { env["CONTENT_TYPE"] = type }
        for field in request.headers {
            let name = "HTTP_" + field.name.uppercased().replacingOccurrences(of: "-", with: "_")
            guard name != "HTTP_CONTENT_TYPE", name != "HTTP_CONTENT_LENGTH", name != "HTTP_PROXY" else { continue }
            env[name] = env[name].map { $0 + ", " + field.value } ?? field.value
        }
        return env
    }

    /// Parses CGI output. Output without a header block is returned as `text/plain`.
    static func parseCGI(_ output: Data) -> HTTPResponse {
        let crlf = output.range(of: Data("\r\n\r\n".utf8))
        let lf = output.range(of: Data("\n\n".utf8))
        let separator = [crlf, lf].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
        guard let separator else {
            return HTTPResponse(status: 200, contentType: "text/plain; charset=utf-8", body: output)
        }
        let headText = String(decoding: output[output.startIndex..<separator.lowerBound], as: UTF8.self)
        var headers = HTTPHeaders()
        var status = 200
        for line in headText.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else {
                return HTTPResponse(status: 200, contentType: "text/plain; charset=utf-8", body: output)
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(" ") else {
                return HTTPResponse(status: 200, contentType: "text/plain; charset=utf-8", body: output)
            }
            if name.lowercased() == "status" {
                status = Int(value.prefix(3)) ?? 500
            } else if !["content-length", "transfer-encoding", "connection"].contains(name.lowercased()) {
                headers.add(name, value)
            }
        }
        if headers["Location"] != nil && status == 200 { status = 302 }
        if headers["Content-Type"] == nil { headers["Content-Type"] = "text/plain; charset=utf-8" }
        guard (100...599).contains(status) else { return .error(500, "Invalid CGI status") }
        return HTTPResponse(status: status, headers: headers, body: .data(Data(output[separator.upperBound...])))
    }
}

/// Synchronous outbound HTTP for WASM guests. Runs on the WASM thread, which blocks while waiting.
nonisolated final class WasmFetcher: @unchecked Sendable {
    let blockPrivate: Bool
    let limits: FunctionLimits
    private let session: URLSession

    init(blockPrivate: Bool, limits: FunctionLimits) {
        self.blockPrivate = blockPrivate
        self.limits = limits
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limits.fetchTimeout
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    deinit { session.finishTasksAndInvalidate() }

    private struct Request: Decodable {
        var method: String?
        var url: String
        var headers: [[String]]?
        /// Base64-encoded body.
        var body: String?
    }

    private struct Response: Encodable {
        var status: Int?
        var headers: [[String]]?
        var body: String?
        var error: String?
    }

    /// Returns a JSON response document; failures are reported inside it as `error`.
    func perform(_ json: Data) -> Data {
        func reply(_ response: Response) -> Data { (try? JSONEncoder().encode(response)) ?? Data("{}".utf8) }

        guard let request = try? JSONDecoder().decode(Request.self, from: json) else {
            return reply(Response(error: "invalid request JSON; expected {method,url,headers,body(base64)}"))
        }
        guard let url = URL(string: request.url), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host else {
            return reply(Response(error: "only absolute http(s) URLs are supported"))
        }
        if blockPrivate && NetworkGuard.resolvesToPrivateAddress(host) {
            return reply(Response(error: "requests to private network addresses are blocked"))
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method ?? "GET"
        for pair in request.headers ?? [] where pair.count == 2 {
            if ["host", "connection", "content-length", "transfer-encoding"].contains(pair[0].lowercased()) { continue }
            urlRequest.addValue(pair[1], forHTTPHeaderField: pair[0])
        }
        if let body = request.body, !body.isEmpty {
            guard let data = Data(base64Encoded: body) else { return reply(Response(error: "body must be base64")) }
            urlRequest.httpBody = data
        }

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome = Response(error: "no response")
        let maxBytes = limits.maxFetchResponseBytes
        session.dataTask(with: urlRequest) { data, response, error in
            defer { semaphore.signal() }
            if let error { outcome = Response(error: error.localizedDescription); return }
            guard let http = response as? HTTPURLResponse else { outcome = Response(error: "non-HTTP response"); return }
            let data = data ?? Data()
            guard data.count <= maxBytes else { outcome = Response(error: "response too large"); return }
            let headers = http.allHeaderFields.map { [String(describing: $0.key).lowercased(), String(describing: $0.value)] }
                .filter { $0[0] != "content-encoding" && $0[0] != "content-length" }
            outcome = Response(status: http.statusCode, headers: headers, body: data.base64EncodedString())
        }.resume()
        semaphore.wait()
        return reply(outcome)
    }
}

/// C callback for `pocket.fetch`.
nonisolated private enum WasmCallbacks {
    static let fetch: pocket_fetch_callback = { userdata, request, requestLength, response, responseLength in
    guard let userdata, let request, let response, let responseLength else { return -1 }
    let fetcher = Unmanaged<WasmFetcher>.fromOpaque(userdata).takeUnretainedValue()
    let result = fetcher.perform(Data(bytes: request, count: requestLength))
    guard let buffer = malloc(max(result.count, 1))?.assumingMemoryBound(to: UInt8.self) else { return -1 }
    result.copyBytes(to: buffer, count: result.count)
    response.pointee = buffer
    responseLength.pointee = result.count
    return 0
    }
}
