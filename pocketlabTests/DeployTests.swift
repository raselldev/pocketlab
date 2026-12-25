import Foundation
import Testing
@testable import pocketlab

@Suite("ZipExtractor")
struct ZipExtractorTests {
    @Test func extractsStoredAndDeflatedEntries() throws {
        var zip = ZipBuilder()
        zip.add("index.html", "<h1>hi</h1>")
        zip.add("assets/app.js", String(repeating: "console.log('x');\n", count: 200), deflate: true)
        zip.add("assets/", "")
        let dir = TempDir()
        defer { dir.cleanup() }
        let written = try ZipExtractor().extract(zip.build(), to: dir.url)
        #expect(written == 2)
        #expect(try String(contentsOf: dir.url.appendingPathComponent("index.html"), encoding: .utf8) == "<h1>hi</h1>")
        let js = try String(contentsOf: dir.url.appendingPathComponent("assets/app.js"), encoding: .utf8)
        #expect(js.count == 18 * 200)
    }

    @Test(arguments: ["../evil.txt", "/etc/passwd", "a/../../evil", "a\\b.txt"])
    func rejectsUnsafePaths(path: String) {
        var zip = ZipBuilder()
        zip.add(path, "x")
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(throws: ZipExtractor.ZipError.self) { try ZipExtractor().extract(zip.build(), to: dir.url) }
        #expect(!FileManager.default.fileExists(atPath: dir.url.deletingLastPathComponent().appendingPathComponent("evil.txt").path))
    }

    @Test func rejectsSymlinks() {
        var zip = ZipBuilder()
        zip.entries.append(.init(path: "link", data: Data("/etc/passwd".utf8), symlink: true))
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(throws: ZipExtractor.ZipError.unsafePath("symlink entries are not allowed")) {
            try ZipExtractor().extract(zip.build(), to: dir.url)
        }
    }

    @Test func detectsCRCMismatch() {
        var zip = ZipBuilder()
        zip.entries.append(.init(path: "a.txt", data: Data("hello".utf8), corruptCRC: true))
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(throws: ZipExtractor.ZipError.self) { try ZipExtractor().extract(zip.build(), to: dir.url) }
    }

    @Test func enforcesSizeLimit() {
        var zip = ZipBuilder()
        zip.add("big.txt", String(repeating: "a", count: 2_000))
        var limits = ZipExtractor.Limits()
        limits.maxTotalUncompressedBytes = 1_000
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(throws: ZipExtractor.ZipError.self) { try ZipExtractor(limits: limits).extract(zip.build(), to: dir.url) }
    }

    @Test func skipsMacMetadata() throws {
        var zip = ZipBuilder()
        zip.add("index.html", "ok")
        zip.add("__MACOSX/._index.html", "junk")
        zip.add(".DS_Store", "junk")
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(try ZipExtractor().extract(zip.build(), to: dir.url) == 1)
    }

    @Test func rejectsGarbage() {
        let dir = TempDir()
        defer { dir.cleanup() }
        #expect(throws: ZipExtractor.ZipError.notAZip) { try ZipExtractor().extract(Data("not a zip".utf8), to: dir.url) }
    }
}

@Suite("DeployStore")
struct DeployStoreTests {
    private func site(_ marker: String) -> Data {
        var zip = ZipBuilder()
        zip.add("index.html", marker)
        return zip.build()
    }

    @Test func deploysRollsBackAndPrunes() throws {
        let dir = TempDir()
        defer { dir.cleanup() }
        let store = DeployStore(root: dir.url, keepReleases: 3)

        var ids: [String] = []
        for i in 1...5 {
            ids.append(try store.deploy(project: "site", zip: site("v\(i)")).id)
        }
        #expect(Set(ids).count == 5)
        let active = try #require(store.activeDeployment(for: "site"))
        #expect(active.info.id == ids[4])
        #expect(try String(contentsOf: active.staticRoot!.appendingPathComponent("index.html"), encoding: .utf8) == "v5")
        #expect(store.releases(of: "site").count == 3)

        let previous = try store.rollback(project: "site")
        #expect(previous.id == ids[3])
        #expect(store.activeDeployment(for: "site")?.info.id == ids[3])

        // A fresh store reads the active pointer back from disk.
        let reopened = DeployStore(root: dir.url, keepReleases: 3)
        #expect(reopened.activeDeployment(for: "site")?.info.id == ids[3])

        #expect(throws: DeployStore.StoreError.self) { try store.deleteDeployment(project: "site", id: ids[3]) }
        try store.deleteDeployment(project: "site", id: ids[4])
        #expect(store.releases(of: "site").count == 2)
    }

    @Test func unwrapsSingleTopLevelFolderAndReadsManifest() throws {
        let dir = TempDir()
        defer { dir.cleanup() }
        let store = DeployStore(root: dir.url)
        var zip = ZipBuilder()
        zip.add("dist/manifest.json", #"{"static":"public","spa":true,"domains":["Blog.lan"]}"#)
        zip.add("dist/public/index.html", "app")
        try store.deploy(project: "blog", zip: zip.build())
        let active = try #require(store.activeDeployment(for: "blog"))
        #expect(active.manifest.spa == true)
        #expect(active.manifest.domains == ["blog.lan"])
        #expect(active.staticRoot?.lastPathComponent == "public")
    }

    @Test func rejectsInvalidInput() {
        let dir = TempDir()
        defer { dir.cleanup() }
        let store = DeployStore(root: dir.url)
        #expect(throws: DeployStore.StoreError.self) { try store.deploy(project: "Bad_Name", zip: site("x")) }
        var zip = ZipBuilder()
        zip.add("manifest.json", #"{"functions":{"runtime":"js","entry":"missing.js"}}"#)
        #expect(throws: Manifest.ValidationError.self) { try store.deploy(project: "fn", zip: zip.build()) }
        var proxy = ZipBuilder()
        proxy.add("manifest.json", #"{"proxy":{"upstream":"ftp://x"}}"#)
        #expect(throws: Manifest.ValidationError.self) { try store.deploy(project: "px", zip: proxy.build()) }
        #expect(store.projects().isEmpty || store.activeDeployment(for: "fn") == nil)
    }

    @Test func deploymentIDsSortChronologically() {
        let a = DeployStore.makeDeploymentID(date: Date(timeIntervalSince1970: 1_000))
        let b = DeployStore.makeDeploymentID(date: Date(timeIntervalSince1970: 2_000))
        #expect(a < b)
    }
}
