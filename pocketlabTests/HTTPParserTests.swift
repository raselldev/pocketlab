import Foundation
import Testing
@testable import pocketlab

@Suite("HTTPParser")
struct HTTPParserTests {
    private func parse(_ raw: String, limits: HTTPParserLimits = HTTPParserLimits()) -> HTTPParser.Event {
        var parser = HTTPParser(limits: limits)
        parser.append(Data(raw.utf8))
        return parser.next()
    }

    private func request(_ event: HTTPParser.Event) -> HTTPRequest? {
        if case .request(let box) = event { return box.request }
        return nil
    }

    @Test func parsesSimpleGet() throws {
        let req = try #require(request(parse("GET /a/b?x=1&y=two+words HTTP/1.1\r\nHost: Site.LAN:8080\r\nAccept: */*\r\n\r\n")))
        #expect(req.method == "GET")
        #expect(req.path == "/a/b")
        #expect(req.query["y"] == "two words")
        #expect(req.host == "site.lan")
        #expect(req.headers["accept"] == "*/*")
        #expect(req.keepAlive)
    }

    @Test func parsesBodyArrivingInPieces() throws {
        var parser = HTTPParser()
        parser.append(Data("POST /deploy HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\nhello".utf8))
        #expect(parser.next() == .needMoreData)
        parser.append(Data(" world".utf8))
        let req = try #require(request(parser.next()))
        #expect(String(decoding: req.body, as: UTF8.self) == "hello world")
    }

    @Test func decodesChunkedBody() throws {
        let raw = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nX-Trailer: y\r\n\r\n"
        let req = try #require(request(parse(raw)))
        #expect(String(decoding: req.body, as: UTF8.self) == "hello world")
        #expect(req.headers["Content-Length"] == "11")
        #expect(req.headers["Transfer-Encoding"] == nil)
    }

    @Test func handlesPipelinedRequests() throws {
        var parser = HTTPParser()
        parser.append(Data("GET /1 HTTP/1.1\r\nHost: x\r\n\r\nGET /2 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n".utf8))
        let first = try #require(request(parser.next()))
        let second = try #require(request(parser.next()))
        #expect(first.path == "/1")
        #expect(second.path == "/2")
        #expect(!second.keepAlive)
        #expect(parser.next() == .needMoreData)
        #expect(parser.isIdle)
    }

    @Test func signalsExpectContinue() {
        var parser = HTTPParser()
        parser.append(Data("PUT / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\nExpect: 100-continue\r\n\r\n".utf8))
        #expect(parser.next() == .expectContinue)
        parser.append(Data("abc".utf8))
        #expect(request(parser.next())?.body == Data("abc".utf8))
    }

    @Test func http10DefaultsToClose() throws {
        let req = try #require(request(parse("GET / HTTP/1.0\r\n\r\n")))
        #expect(!req.keepAlive)
    }

    @Test(arguments: [
        ("GET / HTTP/1.1\r\n\r\n", 400),                                                   // missing Host
        ("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", 400),                             // duplicate Host
        ("GET / HTTP/2.0\r\nHost: x\r\n\r\n", 505),
        ("GET http://evil/ HTTP/1.1\r\nHost: x\r\n\r\n", 400),                             // absolute-form (open proxy)
        ("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: -1\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", 400),
        ("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: gzip\r\n\r\n", 501),
        ("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
        ("GE T / HTTP/1.1\r\nHost: x\r\n\r\n", 400),
    ])
    func rejectsMalformedRequests(raw: String, status: Int) {
        guard case .failure(let code, _) = parse(raw) else {
            Issue.record("expected failure for \(raw.debugDescription)")
            return
        }
        #expect(code == status)
    }

    @Test func enforcesLimits() {
        var limits = HTTPParserLimits()
        limits.maxBodyBytes = 10
        limits.maxHeaderBytes = 64
        if case .failure(let code, _) = parse("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\n", limits: limits) {
            #expect(code == 413)
        } else {
            Issue.record("expected 413")
        }
        let longHeader = "GET / HTTP/1.1\r\nHost: x\r\nX: " + String(repeating: "a", count: 100) + "\r\n\r\n"
        if case .failure(let code, _) = parse(longHeader, limits: limits) {
            #expect(code == 431)
        } else {
            Issue.record("expected 431")
        }
        let chunked = "POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nb\r\nhello world\r\n0\r\n\r\n"
        if case .failure(let code, _) = parse(chunked, limits: limits) {
            #expect(code == 413)
        } else {
            Issue.record("expected 413 for chunked")
        }
    }
}
