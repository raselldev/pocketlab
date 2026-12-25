import Foundation
import Testing
@testable import pocketlab

/// Answers GitHub requests from memory.
private final class GitHubStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var respond: (URLRequest) -> (Int, Data) = { _ in (500, Data()) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.respond(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("GitHubSync", .serialized)
struct GitHubSyncTests {
    private func makeSync(_ dir: TempDir) -> (GitHubSync, DeployStore) {
        let store = DeployStore(root: dir.url)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubStub.self]
        let keychain = KeychainStore(service: "dev.pocketlab.tests.github")
        return (GitHubSync(store: store, root: dir.url, keychain: keychain, configuration: configuration), store)
    }

    private func serveRelease() {
        var zip = ZipBuilder()
        zip.add("index.html", "from github")
        let archive = zip.build()
        let json = """
        {"tag_name":"v1","assets":[{"id":7,"name":"pocket.zip","url":"https://api.github.com/assets/7","size":\(archive.count)}]}
        """
        GitHubStub.respond = { request in
            request.url!.path == "/assets/7" ? (200, archive) : (200, Data(json.utf8))
        }
    }

    @Test func connectDeploysThenReportsUpToDate() async throws {
        let dir = TempDir()
        defer { dir.cleanup() }
        let (sync, store) = makeSync(dir)
        serveRelease()
        try await sync.connect(project: "site", config: .init(repo: "me/site", intervalMinutes: 5), token: nil)
        #expect(store.activeDeployment(for: "site")?.info.label == "v1")
        #expect(sync.config(for: "site")?.lastAssetID == 7)
        guard case .upToDate("v1") = try await sync.sync(project: "site") else {
            Issue.record("expected up to date")
            return
        }
        #expect(store.releases(of: "site").count == 1)
    }

    @Test func failedConnectSavesNothing() async {
        let dir = TempDir()
        defer { dir.cleanup() }
        let (sync, _) = makeSync(dir)
        GitHubStub.respond = { _ in (404, Data()) }
        await #expect(throws: (any Error).self) {
            try await sync.connect(project: "site", config: .init(repo: "me/site"), token: nil)
        }
        #expect(sync.config(for: "site") == nil)
    }

    @Test func failedSyncRecordsError() async {
        let dir = TempDir()
        defer { dir.cleanup() }
        let (sync, _) = makeSync(dir)
        sync.setConfig(.init(repo: "me/site"), token: nil, project: "site")
        GitHubStub.respond = { _ in (401, Data()) }
        await #expect(throws: (any Error).self) { try await sync.sync(project: "site") }
        #expect(sync.config(for: "site")?.lastError?.contains("token") == true)
    }

    @Test(arguments: ["me/site", "https://github.com/me/site", "https://github.com/me/site.git", "git@github.com:me/site.git", " github.com/me/site/ "])
    func normalizesRepo(input: String) {
        #expect(GitHubSync.normalizedRepo(input) == "me/site")
    }

    @Test(arguments: ["", "site", "me/", "me/..", "me/site/tree", "me/si te"])
    func rejectsInvalidRepo(input: String) {
        #expect(GitHubSync.normalizedRepo(input) == nil)
    }

    @Test func bundledWorkflowMatchesTemplate() throws {
        let template = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("templates/github/pocket-release.yml")
        #expect(try String(contentsOf: template, encoding: .utf8) == GitHubWorkflow.yaml)
    }
}
