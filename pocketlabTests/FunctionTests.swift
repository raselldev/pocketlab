import Foundation
import Testing
@testable import pocketlab

@Suite("JS functions")
struct JSFunctionTests {
    private func worker(_ source: String, env: [String: String] = [:], limits: FunctionLimits = FunctionLimits(),
                        logs: LogStore = LogStore()) async throws -> JSWorker {
        try await JSWorker.make(project: "test", key: "k", source: source, env: env,
                                logs: logs, limits: limits, blockPrivateNetwork: false)
    }

    private func call(_ worker: JSWorker, _ method: String = "GET", _ url: String = "http://site.lan/hello?name=pocket",
                      headers: [[String]] = [], body: Data = Data()) async -> HTTPResponse {
        await worker.handle(method: method, url: url, headers: headers, body: body)
    }

    @Test func runsEsmDefaultExport() async throws {
        let w = try await worker("""
        export default {
          async fetch(request, env) {
            const url = new URL(request.url);
            return Response.json({ path: url.pathname, name: url.searchParams.get("name"), greeting: env.GREETING });
          }
        };
        """, env: ["GREETING": "hi"])
        defer { w.dispose() }
        let response = await call(w)
        #expect(response.status == 200)
        #expect(response.headers["content-type"] == "application/json")
        let json = try JSONSerialization.jsonObject(with: response.bodyData) as? [String: String]
        #expect(json == ["path": "/hello", "name": "pocket", "greeting": "hi"])
    }

    @Test func runsEsbuildStyleExportAndServiceWorkerStyle() async throws {
        let esbuild = try await worker("""
        var src_default = { fetch: () => new Response("esbuild") };
        export {
          src_default as default
        };
        """)
        defer { esbuild.dispose() }
        #expect(await call(esbuild).bodyText == "esbuild")

        let sw = try await worker("""
        addEventListener("fetch", (event) => event.respondWith(new Response("sw", { status: 202 })));
        """)
        defer { sw.dispose() }
        let response = await call(sw)
        #expect(response.status == 202)
        #expect(response.bodyText == "sw")

        let cjs = try await worker("module.exports = { fetch: () => new Response('cjs') };")
        defer { cjs.dispose() }
        #expect(await call(cjs).bodyText == "cjs")
    }

    @Test func echoesBinaryBodyAndHeaders() async throws {
        let w = try await worker("""
        export default {
          async fetch(req) {
            const bytes = new Uint8Array(await req.arrayBuffer());
            const reversed = bytes.slice().reverse();
            const h = new Headers({ "x-method": req.method, "x-len": String(bytes.length) });
            h.append("set-cookie", "a=1");
            h.append("set-cookie", "b=2");
            return new Response(reversed, { status: 201, headers: h });
          }
        };
        """)
        defer { w.dispose() }
        let response = await call(w, "POST", headers: [["content-type", "application/octet-stream"]], body: Data([1, 2, 3, 255]))
        #expect(response.status == 201)
        #expect(response.bodyData == Data([255, 3, 2, 1]))
        #expect(response.headers["x-method"] == "POST")
        #expect(response.headers.values("set-cookie") == ["a=1", "b=2"])
    }

    @Test func providesWebAPIs() async throws {
        let w = try await worker("""
        export default {
          async fetch() {
            const enc = new TextEncoder().encode("héllo");
            const dec = new TextDecoder().decode(enc);
            const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode("abc")));
            const hex = [...digest].map((b) => b.toString(16).padStart(2, "0")).join("");
            const u = new URL("../b?x=1#f", "https://Example.com:443/a/c");
            await new Promise((r) => setTimeout(r, 5));
            return Response.json({
              len: enc.length, dec, hex, b64: btoa("hi"), un: atob("aGk="),
              href: u.href, host: u.host, uuid: crypto.randomUUID().length,
              params: new URLSearchParams({ a: "1 2", b: "&" }).toString(),
            });
          }
        };
        """)
        defer { w.dispose() }
        let response = await call(w)
        let json = try #require(try JSONSerialization.jsonObject(with: response.bodyData) as? [String: Any])
        #expect(json["len"] as? Int == 6)
        #expect(json["dec"] as? String == "héllo")
        #expect(json["hex"] as? String == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(json["b64"] as? String == "aGk=")
        #expect(json["un"] as? String == "hi")
        #expect(json["href"] as? String == "https://example.com/b?x=1#f")
        #expect(json["host"] as? String == "example.com")
        #expect(json["uuid"] as? Int == 36)
        #expect(json["params"] as? String == "a=1+2&b=%26")
    }

    @Test func reportsExceptionsAs500AndLogs() async throws {
        let logs = LogStore()
        let w = try await worker("""
        export default { fetch() { console.log("before"); throw new Error("boom"); } };
        """, logs: logs)
        defer { w.dispose() }
        let response = await call(w)
        #expect(response.status == 500)
        #expect(response.bodyText.contains("boom"))
        let lines = logs.functionLines(project: "test")
        #expect(lines.contains { $0.message == "before" })
        #expect(lines.contains { $0.level == "error" && $0.message.contains("boom") })
    }

    @Test func timesOutWhenFunctionNeverResponds() async throws {
        var limits = FunctionLimits()
        limits.executionTimeout = 0.3
        let w = try await worker("export default { fetch: () => new Promise(() => {}) };", limits: limits)
        defer { w.dispose() }
        let response = await call(w)
        #expect(response.status == 504)
        #expect(!w.isPoisoned) // The event loop was free; only the request hung.
    }

    @Test func rejectsBundlesWithoutHandler() async {
        await #expect(throws: JSWorker.LoadError.self) { _ = try await worker("const x = 1;") }
        await #expect(throws: JSWorker.LoadError.self) { _ = try await worker("this is not javascript") }
    }

    @Test func fetchRejectsNonHTTPURLs() async throws {
        let w = try await worker("""
        export default {
          async fetch() {
            try { await fetch("file:///etc/passwd"); return new Response("no"); }
            catch (e) { return new Response(String(e.message)); }
          }
        };
        """)
        defer { w.dispose() }
        #expect(await call(w).bodyText.contains("only absolute http(s) URLs"))
    }

    @Test func transformHandlesExportForms() {
        let out = JSModuleTransform.transform("export const a = 1;\nexport function b() {}\nexport default b;\n")
        #expect(out.contains("const a = 1;"))
        #expect(out.contains("function b() {}"))
        #expect(out.contains("globalThis.__pocket_default = b;"))
        #expect(!out.contains("export"))
    }
}

@Suite("WASM functions")
struct WasmFunctionTests {
    private func host() -> (WasmHost, TempDir, LogStore) {
        let dir = TempDir()
        let logs = LogStore()
        let host = WasmHost(env: EnvStore(root: dir.url), logs: logs, settings: SettingsStore(root: dir.url), limits: FunctionLimits())
        return (host, dir, logs)
    }

    private func deployment(_ bytes: [UInt8], in dir: TempDir, id: String = "d1") throws -> ActiveDeployment {
        let root = dir.url.appendingPathComponent("bundle-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(bytes).write(to: root.appendingPathComponent("main.wasm"))
        var manifest = Manifest()
        manifest.functions = .init(runtime: .wasm, entry: "main.wasm")
        let info = DeploymentInfo(id: id, project: "wasm", createdAt: Date(), fileCount: 1, bytes: UInt64(bytes.count), kind: manifest.kind)
        return ActiveDeployment(info: info, manifest: manifest, root: root)
    }

    @Test func runsWasiCommandAndParsesCGI() async throws {
        let (host, dir, _) = host()
        defer { dir.cleanup() }
        let response = await host.handle(makeRequest("GET", "/hello"), deployment: try deployment(WasmFixtures.hello, in: dir),
                                         url: "http://localhost/hello", path: "/hello")
        #expect(response.status == 201)
        #expect(response.headers["X-Pocket"] == "wasm")
        #expect(response.bodyText == "hello wasm")
    }

    @Test func stopsRunawayCodeWithGas() async throws {
        let (host, dir, logs) = host()
        defer { dir.cleanup() }
        host.gasLimit = 50_000_000
        let response = await host.handle(makeRequest("GET", "/"), deployment: try deployment(WasmFixtures.infiniteLoop, in: dir),
                                         url: "http://localhost/", path: "/")
        #expect(response.status == 504)
        #expect(logs.functionLines(project: "wasm").contains { $0.message.contains("budget") })
    }

    @Test func rejectsNonWasm() async throws {
        let (host, dir, _) = host()
        defer { dir.cleanup() }
        let response = await host.handle(makeRequest("GET", "/"), deployment: try deployment(Array("nope".utf8), in: dir),
                                         url: "http://localhost/", path: "/")
        #expect(response.status == 500)
    }

    @Test func cgiParsing() {
        let parsed = WasmHost.parseCGI(Data("Status: 404\r\nContent-Type: application/json\r\n\r\n{}".utf8))
        #expect(parsed.status == 404)
        #expect(parsed.headers["Content-Type"] == "application/json")
        #expect(parsed.bodyText == "{}")
        let redirect = WasmHost.parseCGI(Data("Location: /x\n\n".utf8))
        #expect(redirect.status == 302)
        let plain = WasmHost.parseCGI(Data("just text".utf8))
        #expect(plain.status == 200)
        #expect(plain.bodyText == "just text")

        var request = makeRequest("POST", "/a?b=1", headers: [("Content-Type", "text/plain"), ("X-Thing", "y")], body: Data("hi".utf8))
        request.remoteAddress = "10.0.0.2"
        let env = WasmHost.cgiEnvironment(request, url: "http://localhost/a?b=1", path: "/a")
        #expect(env["REQUEST_METHOD"] == "POST")
        #expect(env["QUERY_STRING"] == "b=1")
        #expect(env["HTTP_X_THING"] == "y")
        #expect(env["CONTENT_LENGTH"] == "2")
        #expect(env["CONTENT_TYPE"] == "text/plain")
    }
}
