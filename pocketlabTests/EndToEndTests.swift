import Foundation
import Testing
@testable import pocketlab

/// Boots real listeners on loopback and talks to them over TCP with URLSession.
@Suite("End to end", .serialized)
struct EndToEndTests {
    final class Harness {
        let dir = TempDir()
        let store: DeployStore
        let settings: SettingsStore
        let tokens: TokenStore
        let management: ManagementAPI
        let edge: EdgeService
        let functions: FunctionHost
        let trafficServer: HTTPServer
        let managementServer: HTTPServer
        let trafficPort: UInt16
        let managementPort: UInt16
        let session: URLSession

        init() async throws {
            store = DeployStore(root: dir.url)
            settings = SettingsStore(root: dir.url)
            let env = EnvStore(root: dir.url, keychain: KeychainStore(service: "dev.pocketlab.tests.\(UUID().uuidString)"))
            let logs = LogStore()
            tokens = TokenStore(keychain: KeychainStore(service: "dev.pocketlab.tests.\(UUID().uuidString)"))
            management = ManagementAPI(store: store, tokens: tokens, pairing: PairingManager(), env: env,
                                       logs: logs, metrics: MetricsCollector(), settings: settings)
            edge = EdgeService(store: store, settings: settings)
            functions = FunctionHost(env: env, logs: logs, settings: settings)
            let functions = self.functions
            let proxy = ReverseProxy()
            edge.setFunctionHandler { await functions.handle($0, deployment: $1, match: $2) }
            edge.setProxyHandler { await proxy.handle($0, deployment: $1, match: $2) }
            management.onEnvChange = { functions.invalidate(project: $0) }

            trafficPort = UInt16.random(in: 20_000...40_000)
            managementPort = trafficPort + 1
            let edge = self.edge
            let management = self.management
            var managementConfig = ServerConfiguration(port: managementPort)
            managementConfig.limits.maxBodyBytes = 50 * 1024 * 1024
            trafficServer = HTTPServer(configuration: ServerConfiguration(port: trafficPort)) { await edge.handle($0) }
            managementServer = HTTPServer(configuration: managementConfig) { await management.handle($0) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            session = URLSession(configuration: configuration)

            try await Self.waitReady(trafficServer)
            try await Self.waitReady(managementServer)
        }

        static func waitReady(_ server: HTTPServer) async throws {
            let ready = AsyncStream<HTTPServer.State> { continuation in
                server.onStateChange = { continuation.yield($0) }
                server.start()
            }
            for await state in ready {
                if state == .ready { return }
                if case .failed(let message) = state { throw URLError(.cannotConnectToHost, userInfo: ["reason": message]) }
            }
        }

        func request(_ method: String, port: UInt16, _ path: String, host: String? = nil, auth: Bool = false,
                     body: Data? = nil, headers: [String: String] = [:]) async throws -> (Int, Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.httpBody = body
            if let host { request.setValue(host, forHTTPHeaderField: "Host") }
            if auth { request.setValue("Bearer \(tokens.token)", forHTTPHeaderField: "Authorization") }
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            let (data, response) = try await session.data(for: request)
            let http = response as! HTTPURLResponse
            return (http.statusCode, data, http)
        }

        /// Raw HTTP/1.1 over TCP; URLSession does not let tests override the Host header.
        func raw(_ method: String, port: UInt16, _ path: String, host: String, body: Data = Data()) async throws -> (Int, String) {
            let connection = UpstreamConnection(host: "127.0.0.1", port: port, tls: false, timeout: 10)
            try await connection.connect()
            var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n"
            if !body.isEmpty { head += "Content-Length: \(body.count)\r\n" }
            try await connection.send(Data((head + "\r\n").utf8) + body)
            var response = Data()
            while let chunk = try await connection.readOrEOF(max: 65_536) { response.append(chunk) }
            connection.cancel()
            let text = String(decoding: response, as: UTF8.self)
            let status = Int(text.split(separator: " ").dropFirst().first ?? "") ?? 0
            let body = text.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
            return (status, body)
        }

        func shutdown() {
            trafficServer.stop()
            managementServer.stop()
            functions.invalidate(project: "*")
            dir.cleanup()
        }
    }

    @Test func deployServeRollbackOverTCP() async throws {
        let h = try await Harness()
        defer { h.shutdown() }

        // Welcome page before anything is deployed.
        let (welcomeStatus, welcome, _) = try await h.request("GET", port: h.trafficPort, "/")
        #expect(welcomeStatus == 200)
        #expect(String(decoding: welcome, as: UTF8.self).contains("Pocket Server is running"))

        // Auth is required.
        let (unauthorized, _, _) = try await h.request("POST", port: h.managementPort, "/deploy?name=site", body: Data("x".utf8))
        #expect(unauthorized == 401)

        var v1 = ZipBuilder()
        v1.add("index.html", "version one", deflate: true)
        let (created, _, _) = try await h.request("POST", port: h.managementPort, "/deploy?name=site", auth: true, body: v1.build())
        #expect(created == 201)

        var v2 = ZipBuilder()
        v2.add("index.html", "version two")
        _ = try await h.request("POST", port: h.managementPort, "/deploy?name=site", auth: true, body: v2.build())

        let (status, body, response) = try await h.request("GET", port: h.trafficPort, "/")
        #expect(status == 200)
        #expect(String(decoding: body, as: UTF8.self) == "version two")
        #expect(response.value(forHTTPHeaderField: "Server") == "PocketServer")

        let (rolledBack, _, _) = try await h.request("POST", port: h.managementPort, "/rollback?name=site", auth: true)
        #expect(rolledBack == 200)
        let (_, after, _) = try await h.request("GET", port: h.trafficPort, "/")
        #expect(String(decoding: after, as: UTF8.self) == "version one")

        let (listStatus, list, _) = try await h.request("GET", port: h.managementPort, "/deployments", auth: true)
        #expect(listStatus == 200)
        #expect(String(decoding: list, as: UTF8.self).contains("\"name\" : \"site\""))

        let (badZip, _, _) = try await h.request("POST", port: h.managementPort, "/deploy?name=site", auth: true, body: Data("nope".utf8))
        #expect(badZip == 422)
    }

    @Test func routesMultipleProjectsAndRunsFunctions() async throws {
        let h = try await Harness()
        defer { h.shutdown() }

        var web = ZipBuilder()
        web.add("index.html", "web home")
        _ = try await h.request("POST", port: h.managementPort, "/deploy?name=web", auth: true, body: web.build())

        var api = ZipBuilder()
        api.add("manifest.json", #"{"static":"public","functions":{"runtime":"js","entry":"api/index.js"}}"#)
        api.add("public/index.html", "api docs")
        api.add("api/index.js", """
        export default {
          async fetch(request, env) {
            const body = request.method === "POST" ? await request.text() : "";
            return Response.json({ path: new URL(request.url).pathname, body, key: env.API_KEY ?? null });
          }
        };
        """)
        let (created, deployBody, _) = try await h.request("POST", port: h.managementPort, "/deploy?name=api", auth: true, body: api.build())
        #expect(created == 201, "\(String(decoding: deployBody, as: UTF8.self))")

        let envBody = Data(#"{"secrets":{"API_KEY":"s3cret"}}"#.utf8)
        let (envStatus, envList, _) = try await h.request("PUT", port: h.managementPort, "/projects/api/env", auth: true, body: envBody)
        #expect(envStatus == 200)
        #expect(!String(decoding: envList, as: UTF8.self).contains("s3cret")) // secret values are never returned

        // Host-based routing.
        let (_, webHome) = try await h.raw("GET", port: h.trafficPort, "/", host: "web.lan")
        #expect(webHome == "web home")
        let (_, apiDocs) = try await h.raw("GET", port: h.trafficPort, "/", host: "api.lan:8080")
        #expect(apiDocs == "api docs")

        // Function under /api, with the secret env var.
        let (fnStatus, fnBody) = try await h.raw("POST", port: h.trafficPort, "/api/users", host: "api.lan", body: Data("hello".utf8))
        #expect(fnStatus == 200)
        let json = try JSONSerialization.jsonObject(with: Data(fnBody.utf8)) as? [String: String]
        #expect(json == ["path": "/api/users", "body": "hello", "key": "s3cret"])

        // Path-prefix routing for raw-IP clients.
        let (_, viaPrefix, _) = try await h.request("GET", port: h.trafficPort, "/api/api/x")
        #expect(String(decoding: viaPrefix, as: UTF8.self).contains("\"path\":\"/api/x\""))

        // Reverse proxy project pointing at the web project's listener.
        var proxy = ZipBuilder()
        proxy.add("manifest.json", #"{"proxy":{"upstream":"http://127.0.0.1:\#(h.trafficPort)","preserveHost":true}}"#)
        _ = try await h.request("POST", port: h.managementPort, "/deploy?name=gw", auth: true, body: proxy.build())
        // /gw/web/ → proxy project "gw" → upstream /web/ (same listener, preserved Host 127.0.0.1) → "web" project.
        let (proxied, proxiedBody, _) = try await h.request("GET", port: h.trafficPort, "/gw/web/", host: "127.0.0.1")
        #expect(proxied == 200)
        #expect(String(decoding: proxiedBody, as: UTF8.self) == "web home")
    }

    @Test func keepAliveAndLargeFile() async throws {
        let h = try await Harness()
        defer { h.shutdown() }
        // ~3.2 MB of varied text (compresses realistically, unlike a single repeated pattern).
        let big = (0..<200_000).map { String(format: "%015lx\n", $0 &* 2_654_435_761) }.joined()
        var zip = ZipBuilder()
        zip.add("big.txt", big, deflate: true)
        let (created, _, _) = try await h.request("POST", port: h.managementPort, "/deploy?name=files", auth: true, body: zip.build())
        #expect(created == 201)
        for _ in 0..<3 {
            let (status, data, response) = try await h.request("GET", port: h.trafficPort, "/big.txt")
            #expect(status == 200)
            #expect(data.count == big.utf8.count)
            #expect(response.value(forHTTPHeaderField: "Content-Type") == "text/plain; charset=utf-8")
        }
        let (headStatus, headBody, headResponse) = try await h.request("HEAD", port: h.trafficPort, "/big.txt")
        #expect(headStatus == 200)
        #expect(headBody.isEmpty)
        #expect(headResponse.value(forHTTPHeaderField: "Content-Length") == String(big.utf8.count))
    }
}
