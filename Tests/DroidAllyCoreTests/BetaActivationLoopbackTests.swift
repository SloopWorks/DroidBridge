import Foundation
import XCTest
@testable import DroidAllyCore

final class BetaActivationLoopbackTests: XCTestCase {
    func testBrowserHandoffOnAnEphemeralIPv4LoopbackPort() async throws {
        let callbacks = AsyncStream<URL>.makeStream()
        let receiver = try BetaActivationLoopback { callbacks.continuation.yield($0) }
        defer {
            receiver.stop()
            callbacks.continuation.finish()
        }
        let endpoint = try await receiver.start()
        XCTAssertEqual(endpoint.host, "127.0.0.1")
        XCTAssertNotNil(endpoint.port)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let bits = String(repeating: "A", count: 43)
        let ignored = try XCTUnwrap(URL(string: endpoint.absoluteString + "?code=" + bits + "&code=" + bits))
        let (_, bad) = try await session.data(from: ignored)
        XCTAssertEqual((bad as? HTTPURLResponse)?.statusCode, 404)

        let callback = try XCTUnwrap(URL(string: endpoint.absoluteString + "?code=" + bits + "&state=" + bits))
        var post = URLRequest(url: callback)
        post.httpMethod = "POST"
        let (_, method) = try await session.data(for: post)
        XCTAssertEqual((method as? HTTPURLResponse)?.statusCode, 404)

        let (body, response) = try await session.data(from: callback)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(http.url?.path, "/droidally/return")
        XCTAssertNil(http.url?.query)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(http.value(forHTTPHeaderField: "Referrer-Policy"), "no-referrer")
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("Return to DroidAlly"))
        var iterator = callbacks.stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertEqual(received, callback)
    }

    func testCancelledListenerCannotRestart() async throws {
        let listener = try BetaActivationLoopback { _ in XCTFail("Unexpected activation callback") }
        listener.stop()
        do {
            _ = try await listener.start()
            XCTFail("Cancelled listener restarted")
        } catch is CancellationError {}
    }
}
