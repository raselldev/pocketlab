import Foundation
import Testing
@testable import pocketlab

@Suite("Router")
struct RouterTests {
    let router = Router(
        domains: ["site": [], "api": ["api.example.lan", "*.api.lan"], "blog": ["blog.home.arpa"], "wild": ["*.lan"]],
        defaultProject: "site"
    )

    @Test func exactDomainWins() {
        #expect(router.resolve(host: "api.example.lan", path: "/x")?.project == "api")
        #expect(router.resolve(host: "blog.home.arpa", path: "/")?.project == "blog")
    }

    @Test func longestWildcardWins() {
        #expect(router.resolve(host: "v2.api.lan", path: "/")?.project == "api")
        #expect(router.resolve(host: "random.lan", path: "/")?.project == "wild")
    }

    @Test func firstLabelMatchesProject() {
        let plain = Router(domains: ["site": [], "blog": []], defaultProject: nil)
        #expect(plain.resolve(host: "blog.home.arpa", path: "/a")?.project == "blog")
        #expect(plain.resolve(host: "unknown.lan", path: "/")?.project == nil)
    }

    @Test func pathPrefixForIPAccess() {
        let match = router.resolve(host: "192.168.1.20", path: "/blog/posts/1")
        #expect(match?.project == "blog")
        #expect(match?.path == "/posts/1")
        #expect(match?.mountPrefix == "/blog")
        #expect(router.resolve(host: "192.168.1.20", path: "/blog", query: "a=1")?.redirect == "/blog/?a=1")
        // `/blogger` is not the `blog` project.
        #expect(router.resolve(host: "192.168.1.20", path: "/blogger")?.project == "site")
    }

    @Test func fallsBackToDefault() {
        #expect(router.resolve(host: "192.168.1.20", path: "/about")?.project == "site")
        let single = Router(domains: ["only": []], defaultProject: nil)
        #expect(single.resolve(host: nil, path: "/")?.project == "only")
        let none = Router(domains: ["a": [], "b": []], defaultProject: nil)
        #expect(none.resolve(host: "10.0.0.1", path: "/") == nil)
    }
}

@Suite("StaticFileHandler")
struct StaticFileHandlerTests {
    let dir: TempDir

    init() {
        dir = TempDir()
        dir.write("index.html", "home")
        dir.write("about.html", "about")
        dir.write("docs/index.html", "docs")
        dir.write("app.js", "js")
        dir.write("manifest.json", "{}")
        dir.write(".env", "SECRET=1")
        dir.write("404.html", "custom 404")
    }

    private func get(_ path: String, spa: Bool = false, headers: [(String, String)] = []) -> HTTPResponse {
        StaticFileHandler(spa: spa).handle(makeRequest("GET", path, headers: headers), root: dir.url, path: path)
    }

    @Test func servesFilesWithMimeTypes() {
        #expect(get("/").bodyText == "home")
        #expect(get("/").headers["Content-Type"] == "text/html; charset=utf-8")
        #expect(get("/app.js").headers["Content-Type"] == "text/javascript; charset=utf-8")
        #expect(get("/about").bodyText == "about") // clean URL
        #expect(get("/docs/").bodyText == "docs")
    }

    @Test func redirectsDirectoriesToTrailingSlash() {
        let response = get("/docs")
        #expect(response.status == 301)
        #expect(response.headers["Location"] == "/docs/")
    }

    @Test func blocksTraversalAndHiddenFiles() {
        #expect(get("/../etc/passwd").status == 400)
        #expect(get("/%2e%2e/%2e%2e/etc/passwd").status == 400)
        #expect(get("/docs/%2e%2e/%2e%2e/x").status == 400)
        #expect(get("/.env").status == 400)
        #expect(get("/manifest.json").status == 400)
    }

    @Test func notFoundAndSPAFallback() {
        let missing = get("/nope")
        #expect(missing.status == 404)
        #expect(missing.bodyText == "custom 404")
        let spa = get("/dashboard/settings", spa: true, headers: [("Accept", "text/html")])
        #expect(spa.status == 200)
        #expect(spa.bodyText == "home")
    }

    @Test func supportsConditionalRequests() throws {
        let first = get("/app.js")
        let etag = try #require(first.headers["ETag"])
        #expect(get("/app.js", headers: [("If-None-Match", etag)]).status == 304)
    }

    @Test func rejectsWrongMethod() {
        let response = StaticFileHandler().handle(makeRequest("POST", "/"), root: dir.url, path: "/")
        #expect(response.status == 405)
    }
}

@Suite("Manifest")
struct ManifestTests {
    @Test func functionRouteDefaults() {
        var manifest = Manifest()
        manifest.functions = .init(runtime: .js, entry: "index.js")
        #expect(manifest.functionRoute == "/")
        manifest.staticDir = "public"
        #expect(manifest.functionRoute == "/api")
        #expect(EdgeService.path("/api/x", isUnder: "/api"))
        #expect(EdgeService.path("/api", isUnder: "/api"))
        #expect(!EdgeService.path("/apix", isUnder: "/api"))
    }

    @Test func hostnameValidation() {
        #expect(Manifest.isValidHostname("blog.lan"))
        #expect(Manifest.isValidHostname("*.blog.lan"))
        #expect(!Manifest.isValidHostname("bad host"))
        #expect(!Manifest.isValidHostname("-x.lan"))
    }
}
