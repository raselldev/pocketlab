import Foundation
import Testing
@testable import pocketlab

struct ServerRestartTests {
    private func server(port: UInt16) -> (HTTPServer, AsyncStream<HTTPServer.State>) {
        let server = HTTPServer(configuration: ServerConfiguration(port: port)) { _ in .text(200, "ok") }
        let (stream, continuation) = AsyncStream.makeStream(of: HTTPServer.State.self)
        server.onStateChange = { continuation.yield($0) }
        return (server, stream)
    }

    /// First state after `starting`.
    private func outcome(_ states: AsyncStream<HTTPServer.State>) async -> HTTPServer.State? {
        for await state in states where state != .starting { return state }
        return nil
    }

    @Test(.timeLimit(.minutes(1))) func rebindsPortOfAServerThatJustStopped() async {
        var (current, states) = server(port: 18_431)
        current.start()
        #expect(await outcome(states) == .ready)
        for _ in 0..<10 {
            current.stop()
            (current, states) = server(port: 18_431)
            current.start()
            #expect(await outcome(states) == .ready)
        }
        current.stop()
    }

    @Test(.timeLimit(.minutes(1))) func reportsAPortThatStaysInUse() async {
        let (first, firstStates) = server(port: 18_432)
        first.start()
        #expect(await outcome(firstStates) == .ready)
        let (second, secondStates) = server(port: 18_432)
        second.start()
        #expect(await outcome(secondStates) == .failed("Port 18432 is already in use by another app."))
        first.stop()
        second.stop()
    }
}
