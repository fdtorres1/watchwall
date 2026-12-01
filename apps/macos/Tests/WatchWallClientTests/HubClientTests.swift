import Foundation
import XCTest
import os
import WatchWallProtocol
@testable import WatchWallClient

// MARK: - Shared helpers

private let exampleToken = "example-token-do-not-use"

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// Reads until `limit` frames arrive or the stream finishes. Returns `nil` on timeout.
private func collectMediaFrames<Frame: Sendable>(
    _ stream: AsyncStream<Frame>,
    limit: Int? = nil,
    timeout: Duration = .seconds(5)
) async -> [Frame]? {
    await withTaskGroup(of: [Frame]?.self) { group in
        group.addTask {
            var frames: [Frame] = []
            for await frame in stream {
                frames.append(frame)
                if frames.count == limit { break }
            }
            return Task.isCancelled ? nil : frames
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// Wraps an in-memory store and counts reads, so tests can prove a refused connection never touched credentials.
private final class CountingTokenStore: TokenStore {
    private let inner: InMemoryTokenStore
    private let loads = OSAllocatedUnfairLock(initialState: 0)

    init(tokens: [String: String] = [:]) {
        inner = InMemoryTokenStore(tokens: tokens)
    }

    var loadCount: Int { loads.withLock { $0 } }

    func loadToken(for account: String) throws -> String? {
        loads.withLock { $0 += 1 }
        return try inner.loadToken(for: account)
    }

    func saveToken(_ token: String, for account: String) throws { try inner.saveToken(token, for: account) }
    func deleteToken(for account: String) throws { try inner.deleteToken(for: account) }
}

// MARK: - URLProtocol stub

private final class StubURLProtocol: URLProtocol {
    struct Response: Sendable {
        var status: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body = Data()
        /// When set, the stub asks the session to follow a redirect with the original request headers.
        var redirectTo: URL?
        var redirectStatus: Int = 302
    }

    typealias Handler = @Sendable (URLRequest) -> Response

    private struct Storage: Sendable {
        var handler: Handler?
        var requests: [URLRequest] = []
        var bodies: [Data] = []
    }

    private static let storage = OSAllocatedUnfairLock(initialState: Storage())

    static func reset(handler: @escaping Handler) {
        storage.withLock { $0 = Storage(handler: handler) }
    }

    static var requests: [URLRequest] { storage.withLock { $0.requests } }
    static var bodies: [Data] { storage.withLock { $0.bodies } }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let body = Self.readBody(of: request)
        let handler = Self.storage.withLock { storage -> Handler? in
            storage.requests.append(request)
            storage.bodies.append(body)
            return storage.handler
        }
        let response = handler?(request) ?? Response(status: 500)
        if let target = response.redirectTo {
            var next = request
            next.url = target
            let redirect = HTTPURLResponse(
                url: request.url!, statusCode: response.redirectStatus, httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
            // If the session's delegate declines the redirect, the 3xx is the final response (as on the real
            // network). When it follows the redirect this protocol instance is already stopped and these are no-ops.
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let http = HTTPURLResponse(
            url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers
        )!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        if !response.body.isEmpty {
            client?.urlProtocol(self, didLoad: response.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

// MARK: - REST client tests

private func jsonResponse(_ text: String, status: Int = 200) -> StubURLProtocol.Response {
    StubURLProtocol.Response(status: status, body: Data(text.utf8))
}

final class HubRESTClientTests: XCTestCase {
    private let endpoint = HubEndpoint.localhostDefault

    private func makeClient(
        token: String? = nil,
        endpoint: HubEndpoint = .localhostDefault,
        handler: @escaping StubURLProtocol.Handler
    ) throws -> HubRESTClient {
        StubURLProtocol.reset(handler: handler)
        let store = InMemoryTokenStore()
        if let token { try store.saveToken(token, for: endpoint.keychainAccount) }
        return HubRESTClient(endpoint: endpoint, tokenStore: store, configuration: StubURLProtocol.configuration())
    }

    private let healthBody = #"{"status":"ok","version":"0.1.0","protocol_version":1}"#

    func testAttachesBearerHeaderWhenTokenStored() async throws {
        let client = try makeClient(token: exampleToken) { [healthBody] _ in
            StubURLProtocol.Response(body: Data(healthBody.utf8))
        }
        let health = try await client.health()
        XCTAssertEqual(health, HealthResponse(status: "ok", version: "0.1.0", protocolVersion: 1))

        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8791/api/v1/health")
    }

    func testOmitsAuthorizationWhenUnauthenticated() async throws {
        let client = try makeClient { [healthBody] _ in
            StubURLProtocol.Response(body: Data(healthBody.utf8))
        }
        _ = try await client.health()
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testBlankStoredTokenIsTreatedAsMissing() async throws {
        let client = try makeClient(token: "  \n") { [healthBody] _ in
            StubURLProtocol.Response(body: Data(healthBody.utf8))
        }
        _ = try await client.health()
        XCTAssertNil(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "Authorization"))
    }

    func testTokenIsLookedUpPerEndpointAccount() async throws {
        let remote = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        let store = InMemoryTokenStore()
        try store.saveToken(exampleToken, for: HubEndpoint.localhostDefault.keychainAccount)
        StubURLProtocol.reset { [healthBody] _ in StubURLProtocol.Response(body: Data(healthBody.utf8)) }
        let client = HubRESTClient(endpoint: remote, tokenStore: store, configuration: StubURLProtocol.configuration())
        _ = try await client.health()
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.url?.absoluteString, "https://hub.watchwall.example:8443/api/v1/health")
    }

    // MARK: Plaintext remote guard

    func testRemotePlaintextHttpIsRejectedBeforeAnyNetworkOrTokenAccess() async throws {
        let remote = try HubEndpoint.parse("http://hub.watchwall.example:8791")
        XCTAssertTrue(remote.isInsecureRemote)
        let store = CountingTokenStore(tokens: [remote.keychainAccount: exampleToken])
        StubURLProtocol.reset { [healthBody] _ in StubURLProtocol.Response(body: Data(healthBody.utf8)) }
        let client = HubRESTClient(endpoint: remote, tokenStore: store, configuration: StubURLProtocol.configuration())
        XCTAssertFalse(client.allowInsecureRemoteTransport)

        func assertRefused(_ operation: () async throws -> Void) async {
            do {
                try await operation()
                XCTFail("expected insecureTransportNotAllowed")
            } catch let error as HubClientError {
                XCTAssertEqual(error, .insecureTransportNotAllowed)
                XCTAssertFalse(error.localizedDescription.contains(exampleToken))
                XCTAssertTrue(error.localizedDescription.contains("https://"))
            } catch {
                XCTFail("unexpected \(error)")
            }
        }
        await assertRefused { _ = try await client.health() }
        await assertRefused { _ = try await client.fetchSnapshot(cameraId: "cam-living-room") }
        await assertRefused { _ = try await client.fetchRelativeImage(path: "/api/v1/thumbnail.jpg") }
        await assertRefused { _ = try await client.fetchRelativeImage(path: "//evil.example/img") }
        await assertRefused {
            _ = try await client.startStream(StreamStartRequest(cameraId: "cam-living-room", profile: .rtsp))
        }
        await assertRefused {
            try await client.stopPlayback(SdPlaybackStopRequest(cameraId: "cam-porch-solar", sessionId: "session-1"))
        }

        XCTAssertTrue(StubURLProtocol.requests.isEmpty, "no request may reach the network")
        XCTAssertEqual(store.loadCount, 0, "the bearer token must not even be read")
    }

    func testRemotePlaintextHttpIsAllowedOnlyWithExplicitOptIn() async throws {
        let remote = try HubEndpoint.parse("http://hub.watchwall.example:8791")
        let store = CountingTokenStore(tokens: [remote.keychainAccount: exampleToken])
        StubURLProtocol.reset { [healthBody] _ in StubURLProtocol.Response(body: Data(healthBody.utf8)) }
        let client = HubRESTClient(
            endpoint: remote,
            tokenStore: store,
            configuration: StubURLProtocol.configuration(),
            allowInsecureRemoteTransport: true
        )
        XCTAssertTrue(client.allowInsecureRemoteTransport)
        _ = try await client.health()
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.url?.absoluteString, "http://hub.watchwall.example:8791/api/v1/health")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
    }

    func testLoopbackPlaintextNeverNeedsOptIn() async throws {
        let client = try makeClient { [healthBody] _ in StubURLProtocol.Response(body: Data(healthBody.utf8)) }
        XCTAssertFalse(client.allowInsecureRemoteTransport)
        _ = try await client.health()
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    // MARK: Redirect policy

    private func assertInsecureRedirectRefused(
        endpoint: HubEndpoint,
        redirectTo target: String,
        allowInsecureRemoteTransport: Bool = false
    ) async throws {
        let store = InMemoryTokenStore()
        try store.saveToken(exampleToken, for: endpoint.keychainAccount)
        let destination = try XCTUnwrap(URL(string: target))
        StubURLProtocol.reset { request in
            request.url == destination
                ? StubURLProtocol.Response(body: Data(#"{"status":"ok","version":"0.1.0","protocol_version":1}"#.utf8))
                : StubURLProtocol.Response(redirectTo: destination)
        }
        let client = HubRESTClient(
            endpoint: endpoint, tokenStore: store, configuration: StubURLProtocol.configuration(),
            allowInsecureRemoteTransport: allowInsecureRemoteTransport
        )
        do {
            _ = try await client.health()
            XCTFail("expected insecureTransportNotAllowed")
        } catch let error as HubClientError {
            XCTAssertEqual(error, .insecureTransportNotAllowed)
            XCTAssertFalse(error.localizedDescription.contains(exampleToken))
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "the redirect target must never be requested")
    }

    func testRedirectFromHttpsToPlaintextIsRefused() async throws {
        let remote = try HubEndpoint.parse("https://hub.watchwall.example")
        try await assertInsecureRedirectRefused(
            endpoint: remote, redirectTo: "http://hub.watchwall.example/api/v1/health"
        )
    }

    func testRedirectFromLoopbackToRemotePlaintextIsRefused() async throws {
        try await assertInsecureRedirectRefused(
            endpoint: .localhostDefault, redirectTo: "http://other.watchwall.example:8791/api/v1/health"
        )
    }

    func testCrossOriginRedirectStripsAuthorizationHeader() async throws {
        let remote = try HubEndpoint.parse("https://hub.watchwall.example")
        let store = InMemoryTokenStore()
        try store.saveToken(exampleToken, for: remote.keychainAccount)
        let destination = try XCTUnwrap(URL(string: "https://other.watchwall.example/api/v1/health"))
        StubURLProtocol.reset { [healthBody] request in
            request.url == destination
                ? StubURLProtocol.Response(body: Data(healthBody.utf8))
                : StubURLProtocol.Response(redirectTo: destination)
        }
        let client = HubRESTClient(endpoint: remote, tokenStore: store, configuration: StubURLProtocol.configuration())
        _ = try await client.health()

        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        XCTAssertEqual(requests.last?.url, destination)
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Authorization"), "the bearer token must not leave the origin")
    }

    func testListCamerasDecodes() async throws {
        let body = """
        {"cameras":[{"id":"cam-living-room","name":"Living Room","power_mode":"wired",
        "capabilities":["rtsp","ptz"],"preferred_profile":"rtsp",
        "stream":{"state":"idle","viewer_count":0},"extra_unknown_field":true}]}
        """
        let client = try makeClient { _ in jsonResponse(body) }
        let response = try await client.listCameras()
        XCTAssertEqual(response.cameras.count, 1)
        XCTAssertEqual(response.cameras.first?.id, "cam-living-room")
        XCTAssertEqual(response.cameras.first?.capabilities, [.rtsp, .ptz])
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/v1/cameras")
    }

    func testListEventsEncodesQueryParameters() async throws {
        let client = try makeClient { _ in jsonResponse(#"{"events":[],"next_cursor":null}"#) }
        let query = EventQuery(
            cameraId: "cam-living-room", kind: .motion, sinceMs: 1_000, untilMs: 2_000, limit: 25, cursor: "ab+/=c d"
        )
        let response = try await client.listEvents(query)
        XCTAssertEqual(response, EventListResponse())

        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertEqual(url.path, "/api/v1/events")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["camera_id"], "cam-living-room")
        XCTAssertEqual(values["kind"], "motion")
        XCTAssertEqual(values["since_ms"], "1000")
        XCTAssertEqual(values["until_ms"], "2000")
        XCTAssertEqual(values["limit"], "25")
        XCTAssertEqual(values["cursor"], "ab+/=c d")
        // `+` must be percent-encoded or the hub would read it as a space.
        XCTAssertTrue(url.absoluteString.contains("cursor=ab%2B%2F%3Dc%20d"), url.absoluteString)
    }

    func testListEventsOmitsUnsetFields() async throws {
        let client = try makeClient { _ in jsonResponse(#"{"events":[]}"#) }
        _ = try await client.listEvents(EventQuery())
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertNil(url.query)
    }

    func testListRecordingsUsesPathIdAndQuery() async throws {
        let client = try makeClient { _ in jsonResponse(#"{"camera_id":"cam-porch-solar","recordings":[]}"#) }
        let response = try await client.listRecordings(
            SdRecordingListRequest(cameraId: "cam-porch-solar", fromMs: 10, toMs: 20, limit: 5)
        )
        XCTAssertEqual(response.cameraId, "cam-porch-solar")
        let url = try XCTUnwrap(StubURLProtocol.requests.last?.url)
        XCTAssertEqual(url.path, "/api/v1/cameras/cam-porch-solar/recordings")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(items.map(\.name), ["from_ms", "to_ms", "limit"])
        XCTAssertEqual(items.compactMap(\.value), ["10", "20", "5"])
    }

    func testStartStreamPostsJsonBody() async throws {
        let client = try makeClient { _ in
            jsonResponse(#"{"camera_id":"cam-living-room","stream_id":7,"profile":"rtsp","state":"connecting"}"#)
        }
        let response = try await client.startStream(
            StreamStartRequest(cameraId: "cam-living-room", profile: .rtsp, idleTimeoutSecs: 30)
        )
        XCTAssertEqual(response.streamId, 7)

        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/cameras/cam-living-room/stream/start")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
        let decoded = try WatchWallJSON.makeDecoder().decode(StreamStartRequest.self, from: try XCTUnwrap(StubURLProtocol.bodies.last))
        XCTAssertEqual(decoded, StreamStartRequest(cameraId: "cam-living-room", profile: .rtsp, idleTimeoutSecs: 30))
    }

    func testStopPlaybackAccepts204() async throws {
        let client = try makeClient { _ in StubURLProtocol.Response(status: 204, headers: [:], body: Data()) }
        try await client.stopPlayback(SdPlaybackStopRequest(cameraId: "cam-porch-solar", sessionId: "session-1"))
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/v1/cameras/cam-porch-solar/playback/stop")
    }

    func testFetchSnapshotReturnsRawBytesAndEscapesPathComponent() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let client = try makeClient { _ in
            StubURLProtocol.Response(headers: ["Content-Type": "image/jpeg"], body: jpeg)
        }
        let data = try await client.fetchSnapshot(cameraId: "cam/odd id")
        XCTAssertEqual(data, jpeg)
        let request = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8791/api/v1/cameras/cam%2Fodd%20id/snapshot")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/jpeg")
    }

    func testFetchRelativeImagePreservesPathAndQueryUnderHubBasePath() async throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example:8443/proxy")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let client = try makeClient(token: exampleToken, endpoint: endpoint) { _ in
            StubURLProtocol.Response(headers: ["Content-Type": "image/jpeg"], body: jpeg)
        }
        let paths = [
            ("/api/v1/thumb%20one.jpg?size=small&cursor=a%2Fb+%3F?tail",
             "/proxy/api/v1/thumb%20one.jpg?size=small&cursor=a%2Fb+%3F?tail"),
            ("/proxy/api/v1/thumbnail.jpg", "/proxy/api/v1/thumbnail.jpg"),
            ("/proxy?size=small", "/proxy?size=small"),
            ("/proxy-other/thumbnail.jpg", "/proxy/proxy-other/thumbnail.jpg"),
        ]
        for (path, expected) in paths {
            let data = try await client.fetchRelativeImage(path: path)
            XCTAssertEqual(data, jpeg)
            let request = try XCTUnwrap(StubURLProtocol.requests.last)
            XCTAssertEqual(request.url?.absoluteString, "https://hub.watchwall.example:8443" + expected)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "image/*")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        }
    }

    func testFetchRelativeImageRejectsInvalidPathsBeforeReadingToken() async throws {
        let store = CountingTokenStore(tokens: [endpoint.keychainAccount: exampleToken])
        StubURLProtocol.reset { _ in StubURLProtocol.Response(status: 500) }
        let client = HubRESTClient(endpoint: endpoint, tokenStore: store, configuration: StubURLProtocol.configuration())
        let paths = [
            "", "thumbnail.jpg", "//evil.example/img", "https://evil.example/img", "/img?url=https://evil.example",
            "/api/../secret", "/api/%2e%2e/secret", "/api/.%2E/secret", "/api/x%2F..%2Fsecret",
            "#fragment", "/img#fragment", "/white space", "/img?bad=\t", "/line\nbreak", "/img\u{0000}",
            "/img\u{FFFF}", "/img%zz", "/img?bad=%zz", "/api\\..\\secret",
        ]
        for (index, path) in paths.enumerated() {
            do {
                _ = try await client.fetchRelativeImage(path: path)
                XCTFail("expected invalidRequest for input \(index)")
            } catch let error as HubClientError {
                guard case .invalidRequest = error else {
                    XCTFail("unexpected hub error for input \(index)")
                    continue
                }
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
        XCTAssertEqual(store.loadCount, 0)
    }

    func testFetchRelativeImageCrossOriginRedirectStripsAuthorization() async throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example/proxy")
        let destination = try XCTUnwrap(URL(string: "https://other.watchwall.example/thumbnail.jpg"))
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let client = try makeClient(token: exampleToken, endpoint: endpoint) { request in
            request.url == destination
                ? StubURLProtocol.Response(headers: ["Content-Type": "image/jpeg"], body: jpeg)
                : StubURLProtocol.Response(redirectTo: destination)
        }

        let data = try await client.fetchRelativeImage(path: "/thumbnail.jpg")

        XCTAssertEqual(data, jpeg)
        let requests = StubURLProtocol.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        XCTAssertEqual(requests.last?.url, destination)
        XCTAssertNil(requests.last?.value(forHTTPHeaderField: "Authorization"))
    }

    func testFetchRelativeImageRedirectKeepsAuthorizationOnlyWithinHubBasePath() async throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example/proxy")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        for (target, keepsAuthorization) in [
            ("/proxy", true),
            ("/proxy/archive/thumbnail.jpg", true),
            ("/proxy-other/thumbnail.jpg", false),
            ("/proxy/%2e%2e/thumbnail.jpg", false),
            ("/thumbnail.jpg", false),
        ] {
            let destination = try XCTUnwrap(URL(string: target, relativeTo: endpoint.baseURL)?.absoluteURL)
            let client = try makeClient(token: exampleToken, endpoint: endpoint) { request in
                request.url == destination
                    ? StubURLProtocol.Response(headers: ["Content-Type": "image/jpeg"], body: jpeg)
                    : StubURLProtocol.Response(redirectTo: destination)
            }

            let data = try await client.fetchRelativeImage(path: "/original.jpg")
            XCTAssertEqual(data, jpeg)
            let requests = StubURLProtocol.requests
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
            XCTAssertEqual(requests.last?.url, destination)
            XCTAssertEqual(
                requests.last?.value(forHTTPHeaderField: "Authorization"),
                keepsAuthorization ? "Bearer \(exampleToken)" : nil,
                target
            )
        }
    }

    func testDotSegmentCameraIdsAreRejectedLocally() async throws {
        let client = try makeClient { _ in StubURLProtocol.Response(status: 500) }
        for bad in ["", ".", ".."] {
            do {
                _ = try await client.fetchSnapshot(cameraId: bad)
                XCTFail("expected rejection of \"\(bad)\"")
            } catch let error as HubClientError {
                guard case .invalidRequest = error else { return XCTFail("unexpected \(error)") }
            }
        }
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    func testUnauthorizedDecodesApiError() async throws {
        let client = try makeClient { _ in
            jsonResponse(#"{"code":"unauthorized","message":"Missing or invalid bearer token"}"#, status: 401)
        }
        do {
            _ = try await client.listCameras()
            XCTFail("expected unauthorized")
        } catch let error as HubClientError {
            XCTAssertEqual(
                error,
                .unauthorized(ApiError(code: .unauthorized, message: "Missing or invalid bearer token"))
            )
        }
    }

    func testUnauthorizedWithoutJsonBodyStillMapsToUnauthorized() async throws {
        let client = try makeClient { _ in
            StubURLProtocol.Response(status: 401, headers: ["Content-Type": "text/plain"], body: Data("nope".utf8))
        }
        do {
            _ = try await client.health()
            XCTFail("expected unauthorized")
        } catch let error as HubClientError {
            XCTAssertEqual(error, .unauthorized(nil))
        }
    }

    func testOtherErrorsCarryStatusAndApiError() async throws {
        let client = try makeClient { _ in
            jsonResponse(
                #"{"code":"camera_offline","message":"Camera cam-porch-solar is offline","details":"camera_id=cam-porch-solar"}"#,
                status: 503
            )
        }
        do {
            _ = try await client.refreshSnapshot(cameraId: "cam-porch-solar")
            XCTFail("expected http error")
        } catch let error as HubClientError {
            XCTAssertEqual(
                error,
                .http(
                    statusCode: 503,
                    apiError: ApiError(
                        code: .cameraOffline,
                        message: "Camera cam-porch-solar is offline",
                        details: "camera_id=cam-porch-solar"
                    )
                )
            )
        }
    }

    func testMalformedSuccessBodyIsDecodingError() async throws {
        let client = try makeClient { _ in jsonResponse(#"{"unexpected":true}"#) }
        do {
            _ = try await client.health()
            XCTFail("expected decoding error")
        } catch let error as HubClientError {
            guard case .decoding = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testErrorDescriptionsNeverContainBearerToken() async throws {
        let client = try makeClient(token: exampleToken) { _ in
            jsonResponse(#"{"code":"unauthorized","message":"Missing or invalid bearer token"}"#, status: 401)
        }
        do {
            _ = try await client.health()
            XCTFail("expected unauthorized")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(exampleToken))
            XCTAssertFalse(String(describing: error).contains(exampleToken))
        }
    }

    func testAuthEndpoints() async throws {
        let client = try makeClient { request in
            if request.url?.path == "/api/v1/auth/status" {
                return jsonResponse(#"{"auth":{"state":"unconfigured"},"updated_at_ms":1767225600000}"#)
            }
            return jsonResponse(#"{"accepted":true,"auth":{"state":"connecting"}}"#)
        }
        let status = try await client.authStatus()
        XCTAssertEqual(status.auth, .unconfigured)
        XCTAssertFalse(status.bridgeConnected)

        let response = try await client.submitAuthChallenge(.twoFactor(challengeId: "challenge-2", code: "000000"))
        XCTAssertTrue(response.accepted)
        XCTAssertEqual(StubURLProtocol.requests.last?.url?.path, "/api/v1/auth/challenge")
        XCTAssertEqual(StubURLProtocol.requests.last?.httpMethod, "POST")
    }

    func testSubmitAuthChallengeRefusesBodyPreservingRedirects() async throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example/proxy")
        let destination = try XCTUnwrap(URL(string: "https://hub.watchwall.example/proxy/other"))
        for status in [307, 308] {
            let client = try makeClient(token: exampleToken, endpoint: endpoint) { request in
                if request.url == destination {
                    return jsonResponse(#"{"accepted":true,"auth":{"state":"connecting"}}"#)
                }
                return StubURLProtocol.Response(redirectTo: destination, redirectStatus: status)
            }
            do {
                _ = try await client.submitAuthChallenge(.twoFactor(challengeId: "challenge-2", code: "000000"))
                XCTFail("Expected HTTP \(status) to be refused")
            } catch let error as HubClientError {
                XCTAssertEqual(error, .transport("Authentication challenge requests cannot follow HTTP redirects."))
            }
            let requests = StubURLProtocol.requests
            XCTAssertEqual(requests.map { $0.url?.path }, ["/proxy/api/v1/auth/challenge"])
            XCTAssertFalse(requests.contains { $0.url == destination })
            XCTAssertEqual(requests.first?.httpMethod, "POST")
            XCTAssertFalse(try XCTUnwrap(StubURLProtocol.bodies.first).isEmpty)
        }
    }
}

// MARK: - Redirect policy delegate

final class HubRedirectPolicyDelegateTests: XCTestCase {
    private struct Outcome {
        var called: Bool
        var request: URLRequest?
    }

    /// Drives the delegate directly. The completion handler is invoked synchronously.
    ///
    /// `from` is the URL of the hop being redirected away from (the 3xx response's URL). It defaults to a plaintext
    /// URL so it never marks the chain as TLS by itself; multi-hop tests pass the previous hop explicitly.
    private func redirect(
        _ delegate: HubRedirectPolicyDelegate,
        to target: String,
        from source: String = "http://unused.watchwall.example",
        authorization: String? = "Bearer \(exampleToken)"
    ) throws -> Outcome {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: try XCTUnwrap(URL(string: "https://unused.watchwall.example")))
        let response = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(URL(string: source)),
            statusCode: 302, httpVersion: "HTTP/1.1", headerFields: [:]
        ))
        var next = URLRequest(url: try XCTUnwrap(URL(string: target)))
        next.setValue(authorization, forHTTPHeaderField: "Authorization")
        let box = OSAllocatedUnfairLock<[URLRequest?]>(initialState: [])
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: next) { result in
            box.withLock { $0.append(result) }
        }
        let results = box.withLock { $0 }
        return Outcome(called: !results.isEmpty, request: results.first ?? nil)
    }

    private func original(_ url: String, allow: Bool = false) throws -> HubRedirectPolicyDelegate {
        HubRedirectPolicyDelegate(allowInsecureRemoteTransport: allow, originalURL: try XCTUnwrap(URL(string: url)))
    }

    func testTlsDowngradeIsRefusedEvenToLoopback() throws {
        let delegate = try original("wss://hub.watchwall.example/ws", allow: true)
        let outcome = try redirect(delegate, to: "ws://127.0.0.1:8791/ws")
        XCTAssertTrue(outcome.called)
        XCTAssertNil(outcome.request)
        XCTAssertTrue(delegate.didBlockInsecureRedirect)
    }

    func testRemotePlaintextTargetIsRefusedWithoutOptInAndAllowedWithIt() throws {
        let strict = try original("ws://127.0.0.1:8791/ws")
        XCTAssertNil(try redirect(strict, to: "http://other.watchwall.example:8791/ws").request)
        XCTAssertTrue(strict.didBlockInsecureRedirect)

        let permissive = try original("ws://127.0.0.1:8791/ws", allow: true)
        let allowed = try redirect(permissive, to: "http://other.watchwall.example:8791/ws")
        XCTAssertNotNil(allowed.request)
        XCTAssertFalse(permissive.didBlockInsecureRedirect)
        XCTAssertNil(allowed.request?.value(forHTTPHeaderField: "Authorization"), "different host: token stripped")
    }

    func testUnparsableOrUnsupportedTargetsAreRefused() throws {
        for target in ["ftp://hub.watchwall.example/file", "mailto:someone@watchwall.example"] {
            let delegate = try original("http://127.0.0.1:8791/api/v1/health")
            let outcome = try redirect(delegate, to: target)
            XCTAssertTrue(outcome.called, target)
            XCTAssertNil(outcome.request, target)
            XCTAssertTrue(delegate.didBlockInsecureRedirect, target)
        }
    }

    func testIntermediateTlsHopThenPlaintextDowngradeIsRefused() throws {
        // http://127.0.0.1:8791 -> https://127.0.0.1:8443 is an upgrade and is allowed, but returning to plaintext
        // afterwards must be refused even though the *original* request was plaintext and the target is loopback.
        let delegate = try original("http://127.0.0.1:8791/api/v1/health")
        let upgrade = try redirect(delegate, to: "https://127.0.0.1:8443/api/v1/health")
        XCTAssertNotNil(upgrade.request)
        XCTAssertFalse(delegate.didBlockInsecureRedirect)

        let downgrade = try redirect(
            delegate, to: "http://127.0.0.1:8791/api/v1/health", from: "https://127.0.0.1:8443/api/v1/health"
        )
        XCTAssertTrue(downgrade.called)
        XCTAssertNil(downgrade.request)
        XCTAssertTrue(delegate.didBlockInsecureRedirect)
    }

    func testHostlessRedirectTargetsAreRefused() throws {
        for target in ["https:/path", "https:foo", "http:/path", "wss:/ws"] {
            let delegate = try original("http://127.0.0.1:8791/api/v1/health")
            let outcome = try redirect(delegate, to: target)
            XCTAssertTrue(outcome.called, target)
            XCTAssertNil(outcome.request, "\(target) has no host and must not be parsed as one")
            XCTAssertTrue(delegate.didBlockInsecureRedirect, target)
        }
    }

    func testSameOriginRedirectKeepsAuthorization() throws {
        let delegate = try original("https://hub.watchwall.example/api/v1")
        let outcome = try redirect(delegate, to: "https://hub.watchwall.example/api/v1/b")
        XCTAssertEqual(outcome.request?.url?.path, "/api/v1/b")
        XCTAssertEqual(outcome.request?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        XCTAssertFalse(delegate.didBlockInsecureRedirect)
    }

    func testOriginChangeInSchemeOrPortStripsAuthorization() throws {
        let upgraded = try original("http://127.0.0.1:8791/api/v1/a")
        XCTAssertNil(try redirect(upgraded, to: "https://127.0.0.1:8791/api/v1/a").request?
            .value(forHTTPHeaderField: "Authorization"))

        let otherPort = try original("https://hub.watchwall.example/api/v1/a")
        let outcome = try redirect(otherPort, to: "https://hub.watchwall.example:8443/api/v1/a")
        XCTAssertNotNil(outcome.request)
        XCTAssertNil(outcome.request?.value(forHTTPHeaderField: "Authorization"))
    }

    func testWebSocketTransportDefaultsToRefusingRemotePlaintext() {
        XCTAssertFalse(URLSessionWebSocketTransport().allowInsecureRemoteTransport)
        XCTAssertTrue(URLSessionWebSocketTransport(allowInsecureRemoteTransport: true).allowInsecureRemoteTransport)
        let transport = URLSessionWebSocketTransport()
        let task = transport.makeTask(for: URLRequest(url: URL(string: "ws://127.0.0.1:8791/ws")!))
        XCTAssertFalse(task.didBlockInsecureRedirect)
        task.cancel(closeCode: .goingAway, reason: nil)
    }
}

// MARK: - Fake WebSocket transport

private final class FakeWebSocketTask: WebSocketSessionTask {
    private struct State: Sendable {
        var inbox: [Result<URLSessionWebSocketTask.Message, any Error>] = []
        var waiter: CheckedContinuation<URLSessionWebSocketTask.Message, any Error>?
        var sent: [URLSessionWebSocketTask.Message] = []
        var closeCodes: [URLSessionWebSocketTask.CloseCode] = []
        var resumed = false
        var cancelled = false
        var statusCode: Int?
        var blockedRedirect = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func resume() { state.withLock { $0.resumed = true } }

    var isResumed: Bool { state.withLock { $0.resumed } }
    var isCancelled: Bool { state.withLock { $0.cancelled } }
    var closeCodes: [URLSessionWebSocketTask.CloseCode] { state.withLock { $0.closeCodes } }
    var upgradeStatusCode: Int? { state.withLock { $0.statusCode } }
    func setUpgradeStatusCode(_ code: Int?) { state.withLock { $0.statusCode = code } }
    var didBlockInsecureRedirect: Bool { state.withLock { $0.blockedRedirect } }
    func setDidBlockInsecureRedirect(_ value: Bool) { state.withLock { $0.blockedRedirect = value } }

    var sentTexts: [String] {
        state.withLock { $0.sent }.compactMap {
            if case let .string(text) = $0 { text } else { nil }
        }
    }

    var sentEnvelopes: [WsClientEnvelope] {
        sentTexts.compactMap { try? WatchWallJSON.makeDecoder().decode(WsClientEnvelope.self, from: Data($0.utf8)) }
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        let cancelled = state.withLock { state -> Bool in
            if state.cancelled { return true }
            state.sent.append(message)
            return false
        }
        if cancelled { throw URLError(.networkConnectionLost) }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            let immediate = state.withLock { state -> Result<URLSessionWebSocketTask.Message, any Error>? in
                if !state.inbox.isEmpty { return state.inbox.removeFirst() }
                if state.cancelled { return .failure(URLError(.cancelled)) }
                state.waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let waiter = state.withLock { state -> CheckedContinuation<URLSessionWebSocketTask.Message, any Error>? in
            state.cancelled = true
            state.closeCodes.append(closeCode)
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(throwing: URLError(.cancelled))
    }

    // MARK: Test drivers

    func push(_ message: URLSessionWebSocketTask.Message) { deliver(.success(message)) }
    func push(json: String) { push(.string(json)) }
    func push(frame: Data) { push(.data(frame)) }
    func fail(with error: any Error) { deliver(.failure(error)) }

    private func deliver(_ result: Result<URLSessionWebSocketTask.Message, any Error>) {
        let waiter = state.withLock { state -> CheckedContinuation<URLSessionWebSocketTask.Message, any Error>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.inbox.append(result)
            return nil
        }
        waiter?.resume(with: result)
    }
}

private final class FakeWebSocketTransport: WebSocketTransport {
    private struct State: Sendable {
        var requests: [URLRequest] = []
        var tasks: [FakeWebSocketTask] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var tasks: [FakeWebSocketTask] { state.withLock { $0.tasks } }

    func makeTask(for request: URLRequest) -> any WebSocketSessionTask {
        let task = FakeWebSocketTask()
        state.withLock {
            $0.requests.append(request)
            $0.tasks.append(task)
        }
        return task
    }

    func waitForTask(at index: Int = 0) async throws -> FakeWebSocketTask {
        let found = await waitUntil { self.tasks.count > index }
        XCTAssertTrue(found, "transport never created task #\(index)")
        return try XCTUnwrap(tasks.count > index ? tasks[index] : nil)
    }
}

private final class EventRecorder: Sendable {
    private let events = OSAllocatedUnfairLock<[HubEvent]>(initialState: [])
    private let task: Task<Void, Never>

    init(stream: AsyncStream<HubEvent>) {
        let events = events
        task = Task {
            for await event in stream {
                events.withLock { $0.append(event) }
            }
        }
    }

    deinit { task.cancel() }

    var all: [HubEvent] { events.withLock { $0 } }

    var states: [ConnectionState] {
        all.compactMap { if case let .stateChanged(state) = $0 { state } else { nil } }
    }

    var frames: [MediaFrame] {
        all.compactMap { if case let .mediaFrame(frame, _) = $0 { frame } else { nil } }
    }

    var warnings: [String] {
        all.compactMap { if case let .nonFatalWarning(text) = $0 { text } else { nil } }
    }

    var endedStreamIds: [UInt32] {
        all.compactMap { if case let .streamEnded(streamId, _) = $0 { streamId } else { nil } }
    }

    var envelopes: [WsServerEnvelope] {
        all.compactMap { if case let .serverEnvelope(envelope, _) = $0 { envelope } else { nil } }
    }
}

// MARK: - Wire fixtures

private enum Wire {
    static func envelope(_ message: String, requestId: String? = nil, protocolVersion: Int = 1) -> String {
        let request = requestId.map { #""request_id":"\#($0)","# } ?? ""
        return #"{"protocol_version":\#(protocolVersion),\#(request)"message":\#(message)}"#
    }

    static func hello(protocolVersion: Int = 1, hubVersion: String = "0.1.0") -> String {
        envelope(
            #"{"type":"hello","hub_version":"\#(hubVersion)","protocol_version":\#(protocolVersion),"cameras":[],"auth":{"state":"unconfigured"}}"#,
            protocolVersion: protocolVersion
        )
    }

    static func streamSubscribed(cameraId: String = "cam-living-room", streamId: UInt32, requestId: String? = nil) -> String {
        envelope(
            #"{"type":"stream_subscribed","camera_id":"\#(cameraId)","stream_id":\#(streamId),"profile":"rtsp","state":"live"}"#,
            requestId: requestId
        )
    }

    static func streamUnsubscribed(cameraId: String = "cam-living-room", streamId: UInt32, requestId: String? = nil) -> String {
        envelope(#"{"type":"stream_unsubscribed","camera_id":"\#(cameraId)","stream_id":\#(streamId)}"#, requestId: requestId)
    }

    static func playbackStarted(streamId: UInt32, sessionId: String = "session-1") -> String {
        envelope(
            #"{"type":"sd_playback_started","session":{"session_id":"\#(sessionId)","camera_id":"cam-porch-solar","recording_id":"rec-1","stream_id":\#(streamId),"started_at_ms":1767225600000}}"#
        )
    }

    static func playbackStopped(streamId: UInt32, sessionId: String = "session-1") -> String {
        envelope(#"{"type":"sd_playback_stopped","camera_id":"cam-porch-solar","session_id":"\#(sessionId)","stream_id":\#(streamId)}"#)
    }

    static func frame(
        streamId: UInt32,
        payload: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65],
        flags: FrameFlags = .keyframe,
        ptsUs: UInt64 = 33_000
    ) throws -> Data {
        try MediaFrame(streamId: streamId, codec: .h264, flags: flags, ptsUs: ptsUs, payload: Data(payload)).encode()
    }

    static func error(code: String = "unauthorized", message: String = "Example error") -> String {
        envelope(#"{"type":"error","error":{"code":"\#(code)","message":"\#(message)"}}"#)
    }

    static func pong(protocolVersion: Int = 1) -> String {
        envelope(#"{"type":"pong","timestamp_ms":1,"server_time_ms":2}"#, protocolVersion: protocolVersion)
    }
}

// MARK: - Connection manager tests

final class HubConnectionManagerTests: XCTestCase {
    private func makeManager(
        endpoint: HubEndpoint = .localhostDefault,
        token: String? = nil,
        transport: FakeWebSocketTransport,
        configuration: HubConnectionConfiguration = HubConnectionConfiguration(
            keepaliveInterval: .zero,
            autoReconnect: false
        )
    ) throws -> HubConnectionManager {
        let store = InMemoryTokenStore()
        if let token { try store.saveToken(token, for: endpoint.keychainAccount) }
        return HubConnectionManager(
            endpoint: endpoint, tokenStore: store, transport: transport, configuration: configuration
        )
    }

    private func waitForState(
        _ manager: HubConnectionManager,
        timeout: Duration = .seconds(5),
        _ predicate: @escaping @Sendable (ConnectionState) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate(await manager.connectionState()) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate(await manager.connectionState())
    }

    private func waitForMetric(
        _ manager: HubConnectionManager,
        timeout: Duration = .seconds(5),
        _ predicate: @escaping @Sendable (HubConnectionMetrics) -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate(await manager.metrics()) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate(await manager.metrics())
    }

    private func handshake(
        _ manager: HubConnectionManager,
        transport: FakeWebSocketTransport,
        taskIndex: Int = 0
    ) async throws -> FakeWebSocketTask {
        let task = try await transport.waitForTask(at: taskIndex)
        task.push(json: Wire.hello())
        let ok = await waitForState(manager) { if case .connected = $0 { true } else { false } }
        XCTAssertTrue(ok, "never reached .connected")
        return task
    }

    // MARK: Upgrade request

    func testUpgradeRequestCarriesBearerTokenWhenStored() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(token: exampleToken, transport: transport)
        await manager.connect()
        _ = try await transport.waitForTask()

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "ws://127.0.0.1:8791/ws")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)")
        XCTAssertTrue(try XCTUnwrap(transport.tasks.first).isResumed)
        await manager.disconnect()
    }

    func testUpgradeRequestOmitsAuthorizationWithoutToken() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        _ = try await transport.waitForTask()
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "Authorization"))
        await manager.disconnect()
    }

    func testRemoteEndpointUsesWssAndItsOwnToken() async throws {
        let transport = FakeWebSocketTransport()
        let remote = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        let manager = try makeManager(endpoint: remote, token: exampleToken, transport: transport)
        await manager.connect()
        _ = try await transport.waitForTask()
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "wss://hub.watchwall.example:8443/ws")
        XCTAssertEqual(
            transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)"
        )
        await manager.disconnect()
    }

    func testConfigureSavesBearerTokenForEndpoint() async throws {
        let transport = FakeWebSocketTransport()
        let store = InMemoryTokenStore()
        let manager = HubConnectionManager(
            tokenStore: store, transport: transport,
            configuration: HubConnectionConfiguration(keepaliveInterval: .zero, autoReconnect: false)
        )
        let remote = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        try await manager.configure(endpoint: remote, bearerToken: "  \(exampleToken)\n")
        XCTAssertEqual(try store.loadToken(for: remote.keychainAccount), exampleToken)
        let loaded = try await manager.loadStoredToken()
        XCTAssertEqual(loaded, exampleToken)

        try await manager.configure(endpoint: remote, bearerToken: "")
        let cleared = try await manager.loadStoredToken(for: remote)
        XCTAssertNil(cleared)

        let client = await manager.restClient()
        XCTAssertEqual(client.endpoint, remote)
    }

    // MARK: Handshake

    func testHelloTransitionsToConnected() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        _ = try await handshake(manager, transport: transport)

        let state = await manager.connectionState()
        XCTAssertEqual(state, .connected(hubVersion: "0.1.0", auth: .unconfigured))
        let sawEnvelope = await waitUntil { !recorder.envelopes.isEmpty }
        XCTAssertTrue(sawEnvelope)
        XCTAssertEqual(recorder.states.first, .disconnected)
        XCTAssertTrue(recorder.states.contains(.connecting))
        XCTAssertTrue(recorder.states.contains(.connected(hubVersion: "0.1.0", auth: .unconfigured)))
        await manager.disconnect()
    }

    func testProtocolVersionMismatchFailsAndCloses() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(keepaliveInterval: .zero, autoReconnect: true)
        )
        await manager.connect()
        let task = try await transport.waitForTask()
        task.push(json: Wire.hello(protocolVersion: 2))

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(task.closeCodes.first, .protocolError)
        // A protocol mismatch is permanent: no reconnect even with autoReconnect on.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.tasks.count, 1)
    }

    func testRejectedBearerTokenFailsWithoutReconnect() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            token: "example-token-wrong",
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(10)
            )
        )
        await manager.connect()
        let task = try await transport.waitForTask()
        task.setUpgradeStatusCode(401)
        task.fail(with: URLError(.badServerResponse))

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("401"))
        XCTAssertFalse(message.contains("example-token-wrong"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.tasks.count, 1)
    }

    func testBlockedInsecureRedirectFailsWithoutReconnect() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            token: exampleToken,
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(10)
            )
        )
        await manager.connect()
        let task = try await transport.waitForTask()
        task.setDidBlockInsecureRedirect(true)
        task.fail(with: URLError(.badServerResponse))

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        XCTAssertEqual(state, .failed(HubClientError.insecureTransportNotAllowed.localizedDescription))
        if case let .failed(message) = state { XCTAssertFalse(message.contains(exampleToken)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.tasks.count, 1, "a refused redirect is permanent: no reconnect")
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.reconnectAttempts, 0)
    }

    // MARK: Plaintext remote guard

    func testRemotePlaintextHubIsRefusedWithoutSocketOrCredentials() async throws {
        let transport = FakeWebSocketTransport()
        let remote = try HubEndpoint.parse("http://hub.watchwall.example:8791")
        let store = CountingTokenStore(tokens: [remote.keychainAccount: exampleToken])
        let manager = HubConnectionManager(
            endpoint: remote, tokenStore: store, transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(5)
            )
        )
        await manager.connect()
        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("Plaintext"))
        XCTAssertFalse(message.contains(exampleToken))

        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(transport.tasks.isEmpty, "no socket may be opened")
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertEqual(store.loadCount, 0, "the bearer token must not be read")

        let client = await manager.restClient()
        XCTAssertFalse(client.allowInsecureRemoteTransport)
    }

    func testRemotePlaintextHubIsAllowedWithExplicitOptIn() async throws {
        let transport = FakeWebSocketTransport()
        let remote = try HubEndpoint.parse("http://hub.watchwall.example:8791")
        let manager = try makeManager(
            endpoint: remote, token: exampleToken, transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: false, allowInsecureRemoteTransport: true
            )
        )
        await manager.connect()
        _ = try await transport.waitForTask()
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "ws://hub.watchwall.example:8791/ws")
        XCTAssertEqual(
            transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)"
        )
        let client = await manager.restClient()
        XCTAssertTrue(client.allowInsecureRemoteTransport)
        await manager.disconnect()
    }

    // MARK: Strict handshake

    func testSendIsRejectedUntilHelloCompletes() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await transport.waitForTask()

        do {
            try await manager.send(.unsubscribeEvents)
            XCTFail("expected notConnected before hello")
        } catch let error as HubConnectionError {
            XCTAssertEqual(error, .notConnected)
        }
        do {
            _ = try await manager.subscribeStream(cameraId: "cam-living-room")
            XCTFail("expected notConnected before hello")
        } catch let error as HubConnectionError {
            XCTAssertEqual(error, .notConnected)
        }
        do {
            try await manager.unsubscribeStream(cameraId: "cam-living-room", streamId: 7)
            XCTFail("expected notConnected before hello")
        } catch let error as HubConnectionError {
            XCTAssertEqual(error, .notConnected)
        }
        XCTAssertTrue(task.sentTexts.isEmpty)

        task.push(json: Wire.hello())
        let connected = await waitForState(manager) { if case .connected = $0 { true } else { false } }
        XCTAssertTrue(connected)
        try await manager.send(.unsubscribeEvents)
        XCTAssertEqual(task.sentEnvelopes.map(\.message), [.unsubscribeEvents])
        await manager.disconnect()
    }

    func testStreamSubscribedBeforeHelloIsAProtocolViolation() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(5)
            )
        )
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await transport.waitForTask()
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(task.closeCodes.first, .protocolError)
        let active = await manager.activeStreamIds()
        XCTAssertTrue(active.isEmpty, "a premature stream_subscribed must never mutate subscriptions")
        XCTAssertTrue(recorder.envelopes.isEmpty, "the premature message must not reach consumers")
        XCTAssertTrue(recorder.frames.isEmpty)

        // A protocol violation is permanent: no reconnect even with autoReconnect on.
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(transport.tasks.count, 1)
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.deliveredMediaFrames, 0)
    }

    func testOtherMessagesBeforeHelloAreRejected() async throws {
        for premature in [
            Wire.pong(),
            Wire.envelope(#"{"type":"stream_unsubscribed","camera_id":"cam-living-room","stream_id":7}"#),
        ] {
            let transport = FakeWebSocketTransport()
            let manager = try makeManager(transport: transport)
            let recorder = EventRecorder(stream: await manager.makeEventStream())
            await manager.connect()
            let task = try await transport.waitForTask()
            task.push(json: premature)
            let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
            XCTAssertTrue(failed, premature)
            XCTAssertEqual(task.closeCodes.first, .protocolError)
            XCTAssertTrue(recorder.envelopes.isEmpty)
        }
    }

    func testBinaryFramesBeforeHelloAreDropped() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await transport.waitForTask()
        task.push(frame: try Wire.frame(streamId: 7))

        let dropped = await waitForMetric(manager) { $0.droppedUnsubscribedFrames == 1 }
        XCTAssertTrue(dropped)
        let warned = await waitUntil { !recorder.warnings.isEmpty }
        XCTAssertTrue(warned)
        XCTAssertTrue(recorder.frames.isEmpty)
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.deliveredMediaFrames, 0)
        XCTAssertFalse(task.isCancelled, "a stray early frame is dropped, not fatal")

        task.push(json: Wire.hello())
        let connected = await waitForState(manager) { if case .connected = $0 { true } else { false } }
        XCTAssertTrue(connected)
        await manager.disconnect()
    }

    func testErrorBeforeHelloIsSurfacedWithoutCompletingHandshake() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await transport.waitForTask()
        task.push(json: Wire.error())

        let surfaced = await waitUntil { !recorder.envelopes.isEmpty }
        XCTAssertTrue(surfaced)
        guard case .error = recorder.envelopes.first?.message else { return XCTFail("expected an error envelope") }
        let state = await manager.connectionState()
        XCTAssertEqual(state, .connecting)
        XCTAssertFalse(task.isCancelled)
        do {
            try await manager.send(.unsubscribeEvents)
            XCTFail("handshake is still pending")
        } catch let error as HubConnectionError {
            XCTAssertEqual(error, .notConnected)
        }
        await manager.disconnect()
    }

    func testEnvelopeWithWrongProtocolVersionAfterHelloFailsConnection() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(5)
            )
        )
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        let envelopesBefore = recorder.envelopes.count

        task.push(json: Wire.pong(protocolVersion: 2))
        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("protocol version 2"))
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(task.closeCodes.first, .protocolError)
        XCTAssertEqual(recorder.envelopes.count, envelopesBefore)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(transport.tasks.count, 1, "a protocol mismatch is permanent")
    }

    private static let futureV2Envelope = Wire.envelope(
        #"{"type":"future_v2_event","payload":123}"#, protocolVersion: 2
    )

    func testUnknownV2EnvelopeBeforeHelloFailsAsProtocolMismatch() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(5)
            )
        )
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await transport.waitForTask()
        task.push(json: Self.futureV2Envelope)

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("protocol version 2"), message)
        XCTAssertEqual(task.closeCodes.first, .protocolError)
        XCTAssertTrue(recorder.warnings.isEmpty, "a version mismatch is fatal, not a skipped warning")
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.undecodableServerMessages, 0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(transport.tasks.count, 1)
    }

    func testUnknownV2EnvelopeAfterHelloFailsAsProtocolMismatch() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true, initialBackoff: .milliseconds(5)
            )
        )
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.push(json: Self.futureV2Envelope)

        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("protocol version 2"), message)
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(task.closeCodes.first, .protocolError)
        XCTAssertTrue(recorder.warnings.isEmpty)
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.undecodableServerMessages, 0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(transport.tasks.count, 1)
    }

    func testHandshakeTimeoutFailsWhenHelloNeverArrives() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: false, handshakeTimeout: .milliseconds(50)
            )
        )
        await manager.connect()
        let task = try await transport.waitForTask()
        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        let state = await manager.connectionState()
        guard case let .failed(message) = state else { return XCTFail("unexpected \(state)") }
        XCTAssertTrue(message.contains("handshake"))
        XCTAssertTrue(task.isCancelled)
    }

    func testHandshakeTimeoutTriggersReconnectWhenEnabled() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true,
                initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(5),
                handshakeTimeout: .milliseconds(50)
            )
        )
        await manager.connect()
        let first = try await transport.waitForTask()
        _ = try await transport.waitForTask(at: 1)
        XCTAssertTrue(first.isCancelled)
        let metrics = await manager.metrics()
        XCTAssertGreaterThanOrEqual(metrics.reconnectAttempts, 1)
        await manager.disconnect()
    }

    func testHelloBeforeDeadlineCancelsTheHandshakeTimeout() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: false, handshakeTimeout: .milliseconds(80)
            )
        )
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        try await Task.sleep(for: .milliseconds(250))
        let state = await manager.connectionState()
        XCTAssertEqual(state, .connected(hubVersion: "0.1.0", auth: .unconfigured))
        XCTAssertFalse(task.isCancelled)
        await manager.disconnect()
    }

    // MARK: Streams & media routing

    func testSubscribeStreamRoutesMediaFrames() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let requestId = try await manager.subscribeStream(cameraId: "cam-living-room", profile: .rtsp, idleTimeoutSecs: 30)
        let sent = try XCTUnwrap(task.sentEnvelopes.last)
        XCTAssertEqual(sent.requestId, requestId)
        XCTAssertEqual(sent.protocolVersion, WatchWallProtocol.version)
        XCTAssertEqual(
            sent.message, .subscribeStream(cameraId: "cam-living-room", profile: .rtsp, idleTimeoutSecs: 30)
        )

        task.push(json: Wire.streamSubscribed(streamId: 7, requestId: requestId))
        task.push(frame: try Wire.frame(streamId: 7))

        let delivered = await waitUntil { recorder.frames.count == 1 }
        XCTAssertTrue(delivered)
        let frame = try XCTUnwrap(recorder.frames.first)
        XCTAssertEqual(frame.header.streamId, 7)
        XCTAssertEqual(frame.header.codec, .h264)
        XCTAssertTrue(frame.header.flags.isKeyframe)
        XCTAssertEqual(frame.payload, Data([0x00, 0x00, 0x00, 0x01, 0x65]))
        let active = await manager.activeStreamIds()
        XCTAssertEqual(active, [7])

        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.deliveredMediaFrames, 1)
        XCTAssertEqual(metrics.droppedUnsubscribedFrames, 0)
        await manager.disconnect()
    }

    func testSubscribeStreamUsesCallerSuppliedRequestId() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let returned = try await manager.subscribeStream(cameraId: "cam-living-room", requestId: "sel-7")
        XCTAssertEqual(returned, "sel-7")
        let sent = try XCTUnwrap(task.sentEnvelopes.last)
        XCTAssertEqual(sent.requestId, "sel-7")
        XCTAssertEqual(sent.message, .subscribeStream(cameraId: "cam-living-room", profile: nil, idleTimeoutSecs: nil))

        let generated = try await manager.subscribeStream(cameraId: "cam-porch-solar")
        XCTAssertTrue(generated.hasPrefix("req-"))
        XCTAssertEqual(task.sentEnvelopes.last?.requestId, generated)
        await manager.disconnect()
    }

    func testUnsubscribeStreamUsesCallerSuppliedRequestId() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let returned = try await manager.unsubscribeStream(
            cameraId: "cam-living-room", streamId: 7, requestId: "unsub-9"
        )
        XCTAssertEqual(returned, "unsub-9")
        let sent = try XCTUnwrap(task.sentEnvelopes.last)
        XCTAssertEqual(sent.requestId, "unsub-9")
        XCTAssertEqual(sent.message, .unsubscribeStream(cameraId: "cam-living-room", streamId: 7))

        let generated = try await manager.unsubscribeStream(cameraId: "cam-living-room", streamId: 8)
        XCTAssertTrue(generated.hasPrefix("req-"))
        XCTAssertEqual(task.sentEnvelopes.last?.requestId, generated)
        await manager.disconnect()
    }

    func testPtzPlaybackAndAuthConvenienceSendersEncodeWireMessages() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        let cameraId = "cam-porch-solar"

        let ptzId = try await manager.sendPtz(
            cameraId: cameraId, command: .step(direction: .left, durationMs: 250, speed: 2),
            requestId: "ptz-1"
        )
        let startId = try await manager.startSdPlayback(
            SdPlaybackStartRequest(cameraId: cameraId, recordingId: "rec-1", startOffsetMs: 500)
        )
        let stopId = try await manager.stopSdPlayback(
            SdPlaybackStopRequest(cameraId: cameraId, sessionId: "session-1"), requestId: "stop-1"
        )
        let authId = try await manager.submitAuthChallenge(.twoFactor(challengeId: "challenge-1", code: "000000"))

        XCTAssertEqual(ptzId, "ptz-1")
        XCTAssertEqual(stopId, "stop-1")
        XCTAssertTrue(startId.hasPrefix("req-"))
        XCTAssertTrue(authId.hasPrefix("req-"))
        XCTAssertNotEqual(startId, authId)
        let expected = [
            Wire.envelope(
                #"{"type":"ptz_command","camera_id":"cam-porch-solar","command":{"action":"step","direction":"left","duration_ms":250,"speed":2}}"#,
                requestId: ptzId
            ),
            Wire.envelope(
                #"{"type":"start_sd_playback","request":{"camera_id":"cam-porch-solar","recording_id":"rec-1","start_offset_ms":500}}"#,
                requestId: startId
            ),
            Wire.envelope(
                #"{"type":"stop_sd_playback","request":{"camera_id":"cam-porch-solar","session_id":"session-1"}}"#,
                requestId: stopId
            ),
            Wire.envelope(
                #"{"type":"submit_auth_challenge","submission":{"kind":"two_factor","challenge_id":"challenge-1","code":"000000"}}"#,
                requestId: authId
            ),
        ]
        func jsonObject(_ text: String) throws -> NSDictionary {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
        }
        XCTAssertEqual(try task.sentTexts.map(jsonObject), try expected.map(jsonObject))
        await manager.disconnect()
    }

    func testFramesForUnsubscribedStreamIdsAreDropped() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(frame: try Wire.frame(streamId: 99)) // arrives before any subscription
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 99))
        task.push(frame: try Wire.frame(streamId: 7))

        let delivered = await waitUntil { recorder.frames.count == 1 }
        XCTAssertTrue(delivered)
        XCTAssertEqual(recorder.frames.map(\.header.streamId), [7])
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedUnsubscribedFrames, 2)
        XCTAssertEqual(metrics.receivedMediaFrames, 3)
        XCTAssertEqual(metrics.deliveredMediaFrames, 1)
        await manager.disconnect()
    }

    func testStreamUnsubscribedStopsRouting() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))
        task.push(json: Wire.streamUnsubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))
        task.push(json: Wire.streamSubscribed(streamId: 8))
        task.push(frame: try Wire.frame(streamId: 8))

        let delivered = await waitUntil { recorder.frames.count == 2 }
        XCTAssertTrue(delivered)
        XCTAssertEqual(recorder.frames.map(\.header.streamId), [7, 8])
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedUnsubscribedFrames, 1)
        let active = await manager.activeStreamIds()
        XCTAssertEqual(active, [8])
        await manager.disconnect()
    }

    func testUnsolicitedStreamUnsubscribedForPreviousCameraDoesNotTearDownReplacementOnReusedStreamId() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        let mediaStream = await manager.makeScopedMediaFrameStream(maxBufferedFrames: 2)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(cameraId: "cam-a", streamId: 7))
        task.push(json: Wire.streamSubscribed(cameraId: "cam-b", streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xB1]))
        task.push(json: Wire.streamUnsubscribed(cameraId: "cam-a", streamId: 7))

        let teardown = WsServerEnvelope(message: .streamUnsubscribed(cameraId: "cam-a", streamId: 7))
        let receivedTeardown = await waitUntil { recorder.envelopes.contains(teardown) }
        XCTAssertTrue(receivedTeardown)
        XCTAssertTrue(recorder.all.contains {
            guard case let .serverEnvelope(envelope, subscription) = $0 else { return false }
            return envelope == teardown && subscription == nil
        })
        let active = await manager.activeStreamIds()
        XCTAssertEqual(active, [7])

        task.push(frame: try Wire.frame(streamId: 7, payload: [0xB2], ptsUs: 66_000))
        let frames = await collectMediaFrames(mediaStream, limit: 2)
        let replacement = StreamSubscriptionInstance(streamId: 7, sequence: 2)
        XCTAssertEqual(frames?.map(\.frame.payload), [Data([0xB1]), Data([0xB2])])
        XCTAssertEqual(frames?.map(\.subscription), [replacement, replacement])
        await manager.disconnect()
    }

    func testSdPlaybackStartedAndStoppedTrackStreamIds() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.playbackStarted(streamId: 21))
        task.push(frame: try Wire.frame(streamId: 21, flags: [.discontinuity, .paramSet]))
        task.push(json: Wire.playbackStopped(streamId: 21))
        task.push(frame: try Wire.frame(streamId: 21))
        task.push(json: Wire.streamSubscribed(streamId: 3))
        task.push(frame: try Wire.frame(streamId: 3))

        let delivered = await waitUntil { recorder.frames.count == 2 }
        XCTAssertTrue(delivered)
        XCTAssertEqual(recorder.frames.map(\.header.streamId), [21, 3])
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedUnsubscribedFrames, 1)
        await manager.disconnect()
    }

    func testSdPlaybackStoppedWithZeroStreamIdEndsTrackedSubscription() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.playbackStarted(streamId: 21))
        task.push(frame: try Wire.frame(streamId: 21))
        let delivered = await waitUntil { recorder.frames.count == 1 }
        XCTAssertTrue(delivered)
        let subscribed = await manager.activeStreamIds()
        XCTAssertEqual(subscribed, [21])

        let stop = Wire.playbackStopped(streamId: 0)
        task.push(json: stop)
        task.push(frame: try Wire.frame(streamId: 21))

        let dropped = await waitForMetric(manager) { $0.droppedUnsubscribedFrames == 1 }
        XCTAssertTrue(dropped)
        let active = await manager.activeStreamIds()
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(recorder.frames.map(\.header.streamId), [21])
        let stopEnvelope = try WatchWallJSON.makeDecoder().decode(WsServerEnvelope.self, from: Data(stop.utf8))
        let ended = await waitUntil {
            recorder.all.contains {
                guard case let .serverEnvelope(envelope, subscription) = $0 else { return false }
                return envelope == stopEnvelope && subscription == StreamSubscriptionInstance(streamId: 21, sequence: 1)
            }
        }
        XCTAssertTrue(ended)
        await manager.disconnect()
    }

    func testDelayedPlaybackStopWithZeroStreamIdLeavesReplacementSubscriptionActive() async throws {
        for endPlaybackFirst in [false, true] {
            let transport = FakeWebSocketTransport()
            let manager = try makeManager(transport: transport)
            let recorder = EventRecorder(stream: await manager.makeEventStream())
            await manager.connect()
            let task = try await handshake(manager, transport: transport)

            task.push(json: Wire.playbackStarted(streamId: 21))
            if endPlaybackFirst {
                task.push(frame: try Wire.frame(streamId: 21, payload: [], flags: .endOfStream))
            }
            task.push(json: Wire.streamSubscribed(cameraId: "cam-porch-solar", streamId: 21))
            task.push(json: Wire.playbackStopped(streamId: 0))
            task.push(frame: try Wire.frame(streamId: 21, payload: [0x65]))

            let replacementDelivered = await waitUntil {
                recorder.frames.contains { $0.header.streamId == 21 && $0.payload == Data([0x65]) }
            }
            XCTAssertTrue(replacementDelivered, "endPlaybackFirst: \(endPlaybackFirst)")
            let active = await manager.activeStreamIds()
            XCTAssertEqual(active, [21])
            await manager.disconnect()
        }
    }

    func testDelayedPlaybackStopWithNonzeroStreamIdLeavesSameCameraReplacementActive() async throws {
        for replacementIsPlayback in [false, true] {
            for endPlaybackFirst in [false, true] {
                let transport = FakeWebSocketTransport()
                let manager = try makeManager(transport: transport)
                let recorder = EventRecorder(stream: await manager.makeEventStream())
                let mediaStream = await manager.makeScopedMediaFrameStream()
                await manager.connect()
                let task = try await handshake(manager, transport: transport)

                task.push(json: Wire.playbackStarted(streamId: 21))
                let end = MediaFrame.endOfStream(streamId: 21, codec: .h264, ptsUs: 1)
                if endPlaybackFirst { task.push(frame: try end.encode()) }
                if replacementIsPlayback {
                    task.push(json: Wire.playbackStarted(streamId: 21, sessionId: "session-2"))
                } else {
                    task.push(json: Wire.streamSubscribed(cameraId: "cam-porch-solar", streamId: 21))
                }
                let stop = Wire.playbackStopped(streamId: 21)
                task.push(json: stop)
                let replacement = try MediaFrame.decode(Wire.frame(streamId: 21, payload: [0x65]))
                task.push(frame: try replacement.encode())

                let stopEnvelope = try WatchWallJSON.makeDecoder().decode(WsServerEnvelope.self, from: Data(stop.utf8))
                let sawUnmatchedStop = await waitUntil {
                    recorder.all.contains {
                        guard case let .serverEnvelope(envelope, subscription) = $0 else { return false }
                        return envelope == stopEnvelope && subscription == nil
                    }
                }
                XCTAssertTrue(sawUnmatchedStop)
                let active = await manager.activeStreamIds()
                XCTAssertEqual(active, [21])
                var expected = [ScopedMediaFrame(
                    subscription: StreamSubscriptionInstance(streamId: 21, sequence: 2), frame: replacement
                )]
                if endPlaybackFirst {
                    expected.insert(ScopedMediaFrame(
                        subscription: StreamSubscriptionInstance(streamId: 21, sequence: 1), frame: end
                    ), at: 0)
                }
                let received = await collectMediaFrames(mediaStream, limit: expected.count)
                XCTAssertEqual(received, expected)
                if replacementIsPlayback {
                    task.push(json: Wire.playbackStopped(streamId: 21, sessionId: "session-2"))
                    let stopped = await waitUntil { await manager.activeStreamIds().isEmpty }
                    XCTAssertTrue(stopped)
                }
                await manager.disconnect()
            }
        }
    }

    func testUnsubscribeStreamDropsLateFramesImmediately() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))
        let first = await waitUntil { recorder.frames.count == 1 }
        XCTAssertTrue(first)
        let subscribed = await manager.activeStreamIds()
        XCTAssertEqual(subscribed, [7])

        try await manager.unsubscribeStream(cameraId: "cam-living-room", streamId: 7)
        let activeAfterSend = await manager.activeStreamIds()
        XCTAssertTrue(activeAfterSend.isEmpty, "the id is removed when the request is sent, not on acknowledgement")

        // The hub has not acknowledged yet (no `stream_unsubscribed`), but late frames must already be dropped.
        task.push(frame: try Wire.frame(streamId: 7))
        let dropped = await waitForMetric(manager) { $0.droppedUnsubscribedFrames == 1 }
        XCTAssertTrue(dropped)
        XCTAssertEqual(recorder.frames.count, 1)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2]))
        let frames = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(frames?.map(\.payload), [Data([0xA2])])
        await manager.disconnect()
    }

    func testReusedStreamIdKeepsLifecycleAndQueuedMediaScopedToEachSubscription() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        let mediaStream = await manager.makeScopedMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let endedFrame = MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 2)
        task.push(json: Wire.streamSubscribed(cameraId: "cam-a", streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1]))
        task.push(frame: try endedFrame.encode())
        task.push(json: Wire.streamSubscribed(cameraId: "cam-b", streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xB1]))
        let receivedFirstLifecycles = await waitUntil { recorder.frames.count == 3 }
        XCTAssertTrue(receivedFirstLifecycles)

        let first = StreamSubscriptionInstance(streamId: 7, sequence: 1)
        let old = StreamSubscriptionInstance(streamId: 7, sequence: 2)
        let replacement = StreamSubscriptionInstance(streamId: 7, sequence: 3)
        let unsubscribeId = try await manager.unsubscribeStream(cameraId: "cam-b", streamId: 7, expectedSubscription: old)
        let newFrame = try MediaFrame.decode(Wire.frame(streamId: 7, payload: [0xC1]))
        task.push(json: Wire.streamSubscribed(cameraId: "cam-c", streamId: 7))
        task.push(frame: try newFrame.encode())
        task.push(json: Wire.streamUnsubscribed(cameraId: "cam-b", streamId: 7, requestId: unsubscribeId))
        let receivedAck = await waitUntil { recorder.envelopes.contains { $0.requestId == unsubscribeId } }
        XCTAssertTrue(receivedAck)

        let sentBefore = task.sentEnvelopes
        for subscription in [first, old] {
            let requestId = try await manager.unsubscribeStream(
                cameraId: "cam-b", streamId: 7, requestId: "stale", expectedSubscription: subscription
            )
            XCTAssertEqual(requestId, "stale")
        }
        XCTAssertEqual(task.sentEnvelopes, sentBefore)
        let active = await manager.activeStreamIds()
        XCTAssertEqual(active, [7])
        let frames = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(frames, [ScopedMediaFrame(subscription: replacement, frame: newFrame)])

        task.push(json: Wire.streamUnsubscribed(cameraId: "cam-c", streamId: 7))
        let receivedTeardown = await waitUntil { recorder.envelopes.last?.message == .streamUnsubscribed(cameraId: "cam-c", streamId: 7) }
        XCTAssertTrue(receivedTeardown)
        let activeAfterTeardown = await manager.activeStreamIds()
        XCTAssertTrue(activeAfterTeardown.isEmpty)

        await manager.disconnect()
        await manager.connect()
        let newTask = try await handshake(manager, transport: transport, taskIndex: 1)
        newTask.push(json: Wire.streamSubscribed(cameraId: "cam-a", streamId: 7))
        let receivedAfterReconnect = await waitUntil { recorder.envelopes.count == 8 }
        XCTAssertTrue(receivedAfterReconnect)
        let subscribed = recorder.all.compactMap { event -> StreamSubscriptionInstance? in
            guard case let .serverEnvelope(envelope, subscription) = event,
                  case .streamSubscribed = envelope.message else { return nil }
            return subscription
        }
        XCTAssertEqual(subscribed, [first, old, replacement, StreamSubscriptionInstance(streamId: 7, sequence: 4)])
        let unsubscribed = recorder.all.compactMap { event -> StreamSubscriptionInstance? in
            guard case let .serverEnvelope(envelope, subscription) = event,
                  case .streamUnsubscribed = envelope.message else { return nil }
            return subscription
        }
        XCTAssertEqual(unsubscribed, [old, replacement])
        let ended = recorder.all.compactMap { event -> StreamSubscriptionInstance? in
            if case let .streamEnded(7, subscription) = event { subscription } else { nil }
        }
        XCTAssertEqual(ended, [first])
        let eventFrames = recorder.all.compactMap { event -> ScopedMediaFrame? in
            if case let .mediaFrame(frame, subscription) = event {
                ScopedMediaFrame(subscription: subscription, frame: frame)
            } else {
                nil
            }
        }
        XCTAssertEqual(eventFrames.map(\.subscription), [first, first, old, replacement])
        XCTAssertEqual(eventFrames.dropFirst().first?.frame, endedFrame)
        await manager.disconnect()
    }

    func testMediaQueuePurgesFramesWhenSwitchingAwayAndBackToTheSameStreamId() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 4)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(cameraId: "cam-a", streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0]))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: []))
        task.push(frame: try MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 2_000).encode())
        let queued = await waitForMetric(manager) { $0.deliveredMediaFrames == 3 }
        XCTAssertTrue(queued)
        try await manager.unsubscribeStream(cameraId: "cam-a", streamId: 7)

        let cameraBRequest = try await manager.subscribeStream(cameraId: "cam-b")
        task.push(json: Wire.streamSubscribed(cameraId: "cam-b", streamId: 8, requestId: cameraBRequest))
        let cameraARequest = try await manager.subscribeStream(cameraId: "cam-a")
        task.push(json: Wire.streamSubscribed(cameraId: "cam-a", streamId: 7, requestId: cameraARequest))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2]))
        let delivered = await waitForMetric(manager) { $0.deliveredMediaFrames == 4 }
        XCTAssertTrue(delivered)

        let frames = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(frames?.map(\.payload), [Data([0xA2])])
        XCTAssertEqual(frames?.map(\.header.streamId), [7])
        await manager.disconnect()
    }

    func testMediaFrameStreamOverflowDropsDeltasUntilKeyframeWithDiscontinuity() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let controlRecorder = EventRecorder(stream: await manager.makeEventStream(includeMediaFrames: false))
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 2)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        // Nothing consumes `mediaStream` while these arrive: the queue holds the first two, the rest overflow it.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .paramSet, ptsUs: 1_000))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: .keyframe, ptsUs: 1_001))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2], flags: [], ptsUs: 1_002))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA3], flags: [], ptsUs: 1_003))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA4], flags: .keyframe, ptsUs: 1_004)) // queue still full
        let received = await waitForMetric(manager) { $0.receivedMediaFrames == 5 }
        XCTAssertTrue(received)
        let afterFlood = await manager.metrics()
        XCTAssertGreaterThan(afterFlood.droppedBackpressureFrames, 0)

        // The queue kept its oldest (still decodable) frames, not the newest.
        var iterator = mediaStream.makeAsyncIterator()
        let first = await iterator.next()
        let second = await iterator.next()
        XCTAssertEqual(first?.payload, Data([0xA0]))
        XCTAssertTrue(first?.header.flags.isParamSet == true)
        XCTAssertEqual(second?.payload, Data([0xA1]))
        XCTAssertTrue(second?.header.flags.isKeyframe == true)

        // The queue has room again, but the stream is still waiting for a keyframe: a delta must not be delivered.
        let droppedBeforeDelta = afterFlood.droppedBackpressureFrames
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA5], flags: [], ptsUs: 1_005))
        let deltaProcessed = await waitForMetric(manager) { $0.receivedMediaFrames == 6 }
        XCTAssertTrue(deltaProcessed)
        let afterDelta = await manager.metrics()
        XCTAssertEqual(afterDelta.droppedBackpressureFrames, droppedBeforeDelta + 1)

        // Recovery yields the cached parameter set and the keyframe in order with their original timestamps.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA6], flags: .keyframe, ptsUs: 1_006))
        let prefix = await iterator.next()
        XCTAssertEqual(prefix?.payload, Data([0xA0]))
        XCTAssertEqual(prefix?.header.flags, [.paramSet, .discontinuity])
        XCTAssertEqual(prefix?.header.ptsUs, 1_000)
        let recovery = await iterator.next()
        XCTAssertEqual(recovery?.payload, Data([0xA6]))
        XCTAssertEqual(recovery?.header.flags, [.keyframe, .discontinuity])
        XCTAssertEqual(recovery?.header.ptsUs, 1_006)

        // Recovered: ordinary frames flow again, and nothing stale was left behind in the queue.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA7], flags: [], ptsUs: 1_007))
        let next = await iterator.next()
        XCTAssertEqual(next?.payload, Data([0xA7]))
        XCTAssertEqual(next?.header.flags, [])

        // The control stream opted out of media, yet still carries every control event.
        let sawSubscribed = await waitUntil { !controlRecorder.envelopes.isEmpty }
        XCTAssertTrue(sawSubscribed)
        XCTAssertTrue(controlRecorder.frames.isEmpty)
        XCTAssertTrue(controlRecorder.states.contains(.connected(hubVersion: "0.1.0", auth: .unconfigured)))
        await manager.disconnect()
    }

    func testOneSlotMediaQueueRecoversWithSeparateParamSetAndKeyframe() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .paramSet, ptsUs: 1_000)) // fills the slot
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: .keyframe, ptsUs: 1_001)) // overflows
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 1 }
        XCTAssertTrue(flooded)

        var iterator = mediaStream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first?.payload, Data([0xA0]))

        // The slot is free but the stream still awaits a keyframe: the delta is discarded.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2], flags: [], ptsUs: 1_002))
        let deltaDropped = await waitForMetric(manager) { $0.droppedBackpressureFrames == 2 }
        XCTAssertTrue(deltaDropped)

        // One slot holds both recovery packets until the consumer reads them in order.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA3], flags: .keyframe, ptsUs: 1_003))
        let prefix = await iterator.next()
        XCTAssertEqual(prefix?.payload, Data([0xA0]))
        XCTAssertEqual(prefix?.header.flags, [.paramSet, .discontinuity])
        let recovery = await iterator.next()
        XCTAssertEqual(recovery?.payload, Data([0xA3]))
        XCTAssertEqual(recovery?.header.flags, [.keyframe, .discontinuity])
        XCTAssertEqual(recovery?.header.ptsUs, 1_003)
        XCTAssertEqual(recovery?.header.streamId, 7)
        let afterRecovery = await manager.metrics()
        XCTAssertEqual(afterRecovery.droppedBackpressureFrames, 2, "recovery itself drops nothing")

        // Recovered: ordinary frames flow again.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA4], flags: [], ptsUs: 1_004))
        let next = await iterator.next()
        XCTAssertEqual(next?.payload, Data([0xA4]))
        XCTAssertEqual(next?.header.flags, [])
        await manager.disconnect()
    }

    func testOneSlotMediaQueueRecoversWhenPacketsTogetherExceedThePayloadLimit() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let paramPayload = Data(repeating: 0xA0, count: 9 * 1024 * 1024)
        let keyframePayload = Data(repeating: 0xA1, count: 9 * 1024 * 1024)
        let paramSet = try MediaFrame(streamId: 7, codec: .h264, flags: .paramSet, ptsUs: 1_000, payload: paramPayload)
        let keyframe = try MediaFrame(streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 1_003, payload: keyframePayload)
        let keyframeBytes = try keyframe.encode()
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try paramSet.encode())
        task.push(frame: keyframeBytes)
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2], flags: []))
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 2 }
        XCTAssertTrue(flooded)

        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original, [paramSet])
        task.push(frame: keyframeBytes)
        let received = await waitForMetric(manager) { $0.receivedMediaFrames == 4 }
        XCTAssertTrue(received)

        let recovered = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(recovered?.map(\.payload), [paramPayload, keyframePayload])
        XCTAssertEqual(recovered?.map(\.header.flags), [[.paramSet, .discontinuity], [.keyframe, .discontinuity]])
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 2)
        await manager.disconnect()
    }

    func testOverflowRecoveryDoesNotReplayAKeyframeCarryingParameterSets() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: [.paramSet, .keyframe]))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: []))
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 1 }
        XCTAssertTrue(flooded)
        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data([0xA0])])

        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA2], flags: .keyframe))
        let recovered = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(recovered?.map(\.payload), [Data([0xA2])])
        XCTAssertEqual(recovered?.map(\.header.flags), [[.keyframe, .discontinuity]])
        await manager.disconnect()
    }

    func testOverflowRecoveryExtractsOnlyParameterSetsFromDroppedCombinedKeyframe() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let originalKeyframe: [UInt8] = [0, 0, 0, 1, 0x65, 0x77]
        let combinedKeyframe: [UInt8] = [
            0, 0, 1, 0x67, 0x42,
            0, 0, 0, 0, 1, 0x68, 0xCE,
            0, 0, 1, 0x65, 0x99,
        ]
        let expectedParamSets = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCE])
        let recoveryKeyframe: [UInt8] = [0, 0, 0, 1, 0x65, 0x88]

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: originalKeyframe))
        task.push(frame: try Wire.frame(streamId: 7, payload: combinedKeyframe, flags: [.keyframe, .paramSet], ptsUs: 34_000))
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 1 }
        XCTAssertTrue(flooded)

        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data(originalKeyframe)])

        task.push(frame: try Wire.frame(streamId: 7, payload: recoveryKeyframe, ptsUs: 35_000))
        let recovered = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(recovered?.map(\.payload), [expectedParamSets, Data(recoveryKeyframe)])
        XCTAssertEqual(recovered?.map(\.header.flags), [[.paramSet, .discontinuity], [.keyframe, .discontinuity]])
        XCTAssertEqual(recovered?.map(\.header.ptsUs), [34_000, 35_000])
        await manager.disconnect()
    }

    func testOverflowRecoveryStripsNonKeyframePictureFromParamSetFrame() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let originalKeyframe: [UInt8] = [0, 0, 0, 1, 0x65, 0x77]
        let combinedPicture: [UInt8] = [
            0, 0, 0, 1, 0x67, 0x42,
            0, 0, 1, 0x41, 0x99,
            0, 0, 1, 0x68, 0xCE, 0, 0,
        ]
        let expectedParamSets = Data([0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xCE])
        let recoveryKeyframe: [UInt8] = [0, 0, 0, 1, 0x65, 0x88]

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: originalKeyframe))
        task.push(frame: try Wire.frame(streamId: 7, payload: combinedPicture, flags: .paramSet, ptsUs: 34_000))
        task.push(frame: try Wire.frame(streamId: 7, payload: recoveryKeyframe, ptsUs: 35_000))
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 2 }
        XCTAssertTrue(flooded)

        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data(originalKeyframe)])

        task.push(frame: try Wire.frame(streamId: 7, payload: recoveryKeyframe, ptsUs: 36_000))
        let recovered = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(recovered?.map(\.payload), [expectedParamSets, Data(recoveryKeyframe)])
        XCTAssertEqual(recovered?.map(\.header.flags), [[.paramSet, .discontinuity], [.keyframe, .discontinuity]])
        XCTAssertEqual(recovered?.map(\.header.ptsUs), [34_000, 36_000])
        await manager.disconnect()
    }

    func testOverflowRecoveryReplaysTheLatestSplitParameterSetGroup() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .paramSet))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: .keyframe))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0x67], flags: .paramSet, ptsUs: 1_002))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0x68], flags: .paramSet, ptsUs: 1_003))
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 3 }
        XCTAssertTrue(flooded)
        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data([0xA0])])

        task.push(frame: try Wire.frame(streamId: 7, payload: [0x65], flags: .keyframe, ptsUs: 1_004))
        let recovered = await collectMediaFrames(mediaStream, limit: 3)
        XCTAssertEqual(recovered?.map(\.payload), [Data([0x67]), Data([0x68]), Data([0x65])])
        XCTAssertEqual(recovered?.map(\.header.flags), [
            [.paramSet, .discontinuity], [.paramSet, .discontinuity], [.keyframe, .discontinuity],
        ])
        XCTAssertEqual(recovered?.map(\.header.ptsUs), [1_002, 1_003, 1_004])
        await manager.disconnect()
    }

    func testOverflowRecoveryPreservesSplitParameterSetsAcrossInterleavedAudio() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .keyframe, ptsUs: 1_000)) // fills the slot
        task.push(frame: try Wire.frame(streamId: 7, payload: [0x67], flags: .paramSet, ptsUs: 1_001)) // SPS
        task.push(frame: try MediaFrame(streamId: 7, codec: .aac, flags: [], ptsUs: 1_002, payload: Data([0xFF, 0xF1])).encode()) // interleaved audio
        task.push(frame: try Wire.frame(streamId: 7, payload: [0x68], flags: .paramSet, ptsUs: 1_003)) // PPS
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 3 }
        XCTAssertTrue(flooded)

        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data([0xA0])])

        task.push(frame: try Wire.frame(streamId: 7, payload: [0x65], flags: .keyframe, ptsUs: 1_004))
        let recovered = await collectMediaFrames(mediaStream, limit: 3)
        XCTAssertEqual(recovered?.map(\.payload), [Data([0x67]), Data([0x68]), Data([0x65])])
        XCTAssertEqual(recovered?.map(\.header.flags), [
            [.paramSet, .discontinuity], [.paramSet, .discontinuity], [.keyframe, .discontinuity],
        ])
        XCTAssertEqual(recovered?.map(\.header.ptsUs), [1_001, 1_003, 1_004])
        await manager.disconnect()
    }

    func testOverflowRecoveryReplaysPriorSPSBeforePartialPPSKeyframe() async throws {
        // Non-Annex-B leading bytes must not be misclassified as Annex-B start codes.
        XCTAssertFalse(AnnexBInspection.inspect(Data([0xA0, 0x00, 0x00, 0x01, 0x67, 0x42]), codec: .h264).hasStartCodes)

        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let sps: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xC0, 0x1E]
        let ppsAndIdr: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x68, 0xCE, 0x3C, 0x80, 0x00, 0x00, 0x00, 0x01, 0x65, 0x88]

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .keyframe, ptsUs: 1_000)) // fills the slot
        task.push(frame: try Wire.frame(streamId: 7, payload: sps, flags: .paramSet, ptsUs: 1_001)) // dropped SPS
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 1 }
        XCTAssertTrue(flooded)

        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data([0xA0])])

        task.push(frame: try Wire.frame(streamId: 7, payload: ppsAndIdr, flags: [.keyframe, .paramSet], ptsUs: 1_002))
        let recovered = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(recovered?.map(\.payload), [Data(sps), Data(ppsAndIdr)])
        XCTAssertEqual(recovered?.map(\.header.flags), [
            [.paramSet, .discontinuity],
            [.keyframe, .paramSet, .discontinuity],
        ])
        await manager.disconnect()
    }

    func testOverflowRecoveryPreservesSPSAcrossDroppedCombinedKeyframeAndPPSUpdate() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let sps: [UInt8] = [0, 0, 0, 1, 0x67, 0x42]
        let pps1: [UInt8] = [0, 0, 0, 1, 0x68, 0xCE]
        let pps2: [UInt8] = [0, 0, 0, 1, 0x68, 0xCF]
        let idr: [UInt8] = [0, 0, 0, 1, 0x65, 0x88]
        let partialKeyframe = pps2 + idr
        let delta: [UInt8] = [0, 0, 0, 1, 0x41, 0x77]

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], ptsUs: 1_000))
        task.push(frame: try Wire.frame(
            streamId: 7, payload: sps + pps1 + idr, flags: [.keyframe, .paramSet], ptsUs: 1_001
        ))
        task.push(frame: try Wire.frame(streamId: 7, payload: pps2, flags: .paramSet, ptsUs: 1_002))
        let firstOverflow = await waitForMetric(manager) { $0.droppedBackpressureFrames == 2 }
        XCTAssertTrue(firstOverflow)
        let original = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(original?.map(\.payload), [Data([0xA0])])

        task.push(frame: try Wire.frame(
            streamId: 7, payload: partialKeyframe, flags: [.keyframe, .paramSet], ptsUs: 1_003
        ))
        let partialRecovery = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(partialRecovery?.map(\.payload), [Data(sps), Data(partialKeyframe)])
        XCTAssertEqual(partialRecovery?.map(\.header.flags), [
            [.paramSet, .discontinuity], [.keyframe, .paramSet, .discontinuity],
        ])
        XCTAssertEqual(partialRecovery?.map(\.header.ptsUs), [1_001, 1_003])

        task.push(frame: try Wire.frame(streamId: 7, payload: delta, flags: [], ptsUs: 1_004))
        task.push(frame: try Wire.frame(streamId: 7, payload: delta, flags: [], ptsUs: 1_005))
        let secondOverflow = await waitForMetric(manager) { $0.droppedBackpressureFrames == 3 }
        XCTAssertTrue(secondOverflow)
        let bufferedDelta = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(bufferedDelta?.map(\.payload), [Data(delta)])
        XCTAssertEqual(bufferedDelta?.map(\.header.ptsUs), [1_004])

        task.push(frame: try Wire.frame(streamId: 7, payload: idr, ptsUs: 1_006))
        let fullRecovery = await collectMediaFrames(mediaStream, limit: 2)
        XCTAssertEqual(fullRecovery?.map(\.payload), [Data(sps + pps2), Data(idr)])
        XCTAssertEqual(fullRecovery?.map(\.header.flags), [[.paramSet, .discontinuity], [.keyframe, .discontinuity]])
        XCTAssertEqual(fullRecovery?.map(\.header.ptsUs), [1_002, 1_006])
        await manager.disconnect()
    }

    func testHEVCParameterSetCachePreservesVPSAndPPSAfterSPSUpdate() throws {
        let vps: [UInt8] = [0, 0, 0, 1, 0x40, 0x01, 0xA0]
        let sps1: [UInt8] = [0, 0, 0, 1, 0x42, 0x01, 0xA1]
        let sps2: [UInt8] = [0, 0, 0, 1, 0x42, 0x01, 0xA2]
        let pps: [UInt8] = [0, 0, 0, 1, 0x44, 0x01, 0xA3]
        let idr: [UInt8] = [0, 0, 0, 1, 0x26, 0x01, 0xA4]
        let initial = AnnexBInspection.inspect(Data(vps + sps1 + pps + idr), codec: .h265)
        let spsUpdate = AnnexBInspection.inspect(Data(sps2), codec: .h265)
        let partialKeyframe = AnnexBInspection.inspect(Data(sps2 + idr), codec: .h265)

        var cache = AnnexBParameterSetCache()
        cache.merge(initial, codec: .h265, ptsUs: 2_000)
        cache.merge(spsUpdate, codec: .h265, ptsUs: 2_001)

        let partialRecovery = try XCTUnwrap(cache.makeRecoveryFrame(streamId: 7, codec: .h265, omitting: partialKeyframe))
        XCTAssertEqual(partialRecovery.payload, Data(vps + pps))
        XCTAssertEqual(partialRecovery.header.flags, .paramSet)
        XCTAssertEqual(partialRecovery.header.ptsUs, 2_000)

        let fullRecovery = try XCTUnwrap(cache.makeRecoveryFrame(streamId: 7, codec: .h265))
        XCTAssertEqual(fullRecovery.payload, Data(vps + sps2 + pps))
        XCTAssertEqual(fullRecovery.header.ptsUs, 2_001)
        XCTAssertNil(cache.makeRecoveryFrame(streamId: 7, codec: .h264))
    }

    func testEndOfStreamIsReportedOnControlStreamEvenWhenMediaQueueIsFull() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let control = EventRecorder(stream: await manager.makeEventStream(includeMediaFrames: false))
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0], flags: .keyframe)) // fills the only slot
        let endOfStream = try MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 2_000).encode()
        task.push(frame: endOfStream)

        let ended = await waitUntil { control.endedStreamIds == [7] }
        XCTAssertTrue(ended, "the control stream must report the end of stream reliably")
        let active = await manager.activeStreamIds()
        XCTAssertFalse(active.contains(7))
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 0, "end-of-stream markers bypass the media queue")

        // Late frames are dropped and another stream can use the slot freed by the purge.
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1], flags: .keyframe))
        let late = await waitForMetric(manager) { $0.droppedUnsubscribedFrames == 1 }
        XCTAssertTrue(late)
        XCTAssertEqual(control.endedStreamIds, [7])
        task.push(json: Wire.streamSubscribed(streamId: 8))
        task.push(frame: try Wire.frame(streamId: 8, payload: [0xA2]))
        let frames = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(frames?.map(\.payload), [Data([0xA2])])
        XCTAssertEqual(frames?.map(\.header.streamId), [8])
        await manager.disconnect()
    }

    func testPlaybackEndOfStreamFollowsAllAcceptedFramesEvenWhenMediaQueueIsFull() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let events = EventRecorder(stream: await manager.makeEventStream())
        let mediaStream = await manager.makeScopedMediaFrameStream(maxBufferedFrames: 2)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let subscription = StreamSubscriptionInstance(streamId: 7, sequence: 1)
        let keyframe = try MediaFrame.decode(Wire.frame(streamId: 7, payload: [0xA0]))
        let delta = try MediaFrame.decode(Wire.frame(streamId: 7, payload: [0xA1], flags: []))
        let end = MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 2_000)
        task.push(json: Wire.playbackStarted(streamId: 7))
        for frame in [keyframe, delta, end] { task.push(frame: try frame.encode()) }

        let ended = await waitUntil { events.endedStreamIds == [7] && events.frames.last == end }
        XCTAssertTrue(ended)
        let active = await manager.activeStreamIds()
        XCTAssertTrue(active.isEmpty)
        let frames = await collectMediaFrames(mediaStream, limit: 3)
        XCTAssertEqual(frames, [keyframe, delta, end].map { ScopedMediaFrame(subscription: subscription, frame: $0) })
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 0)
        await manager.disconnect()
    }

    func testMediaQueueEnforcesAggregateByteBudgetAcrossStreams() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeScopedMediaFrameStream(maxBufferedFrames: 8)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let payload = Data(repeating: 0x65, count: 11 * 1024 * 1024)
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(json: Wire.playbackStarted(streamId: 8))
        for streamId: UInt32 in [7, 8, 8] {
            let frame = try MediaFrame(streamId: streamId, codec: .h264, flags: .keyframe, ptsUs: 0, payload: payload)
            task.push(frame: try frame.encode())
        }
        let end = MediaFrame.endOfStream(streamId: 8, codec: .h264, ptsUs: 2_000)
        task.push(frame: try end.encode())

        let received = await waitForMetric(manager) { $0.receivedMediaFrames == 4 }
        XCTAssertTrue(received)
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 1)
        let frames = await collectMediaFrames(mediaStream, limit: 3)
        XCTAssertEqual(frames?.map(\.frame.header.streamId), [7, 8, 8])
        XCTAssertEqual(frames?.map(\.frame.payload.count), [payload.count, payload.count, 0])
        XCTAssertEqual(frames?.last?.frame, end)
        await manager.disconnect()
    }

    func testEndOfStreamPurgesQueuedFramesBeforeTheSameStreamIdIsReused() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let control = EventRecorder(stream: await manager.makeEventStream(includeMediaFrames: false))
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 4)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA0]))
        task.push(frame: try MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 5).encode())
        let ended = await waitUntil { control.endedStreamIds == [7] }
        XCTAssertTrue(ended)
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7, payload: [0xA1]))
        let frames = await collectMediaFrames(mediaStream, limit: 1)
        XCTAssertEqual(frames?.map(\.payload), [Data([0xA1])])
        XCTAssertEqual(frames?.map(\.header.flags), [.keyframe])
        await manager.disconnect()
    }

    func testWaitingMediaReaderReceivesFreshFrameAfterEndOfStreamAndStreamIdReuse() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let control = EventRecorder(stream: await manager.makeEventStream(includeMediaFrames: false))
        let eventsWithMedia = EventRecorder(stream: await manager.makeEventStream(includeMediaFrames: true))
        let mediaStream = await manager.makeMediaFrameStream(finishOnDisconnect: true)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.push(json: Wire.streamSubscribed(streamId: 7))
        let endOfStream = try MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 5).encode()
        let freshFrame = try Wire.frame(streamId: 7, payload: [0xB1])

        let nextTask = Task {
            var iterator = mediaStream.makeAsyncIterator()
            return await iterator.next()
        }
        let readerWaiting = await waitUntil { await manager.hasWaitingMediaReader }
        XCTAssertTrue(readerWaiting, "the media reader must be suspended before the end of stream")
        task.push(frame: endOfStream)
        let ended = await waitUntil { control.endedStreamIds == [7] }
        XCTAssertTrue(ended)
        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: freshFrame)
        let delivered = await waitForMetric(manager) { $0.deliveredMediaFrames == 2 }
        XCTAssertTrue(delivered)
        let sawMedia = await waitUntil { eventsWithMedia.frames.count == 2 }
        XCTAssertTrue(sawMedia)
        XCTAssertEqual(eventsWithMedia.frames.map(\.header.flags), [.endOfStream, .keyframe])

        await manager.disconnect()
        let frame = await nextTask.value
        XCTAssertEqual(frame?.header.streamId, 7)
        XCTAssertEqual(frame?.header.flags, .keyframe)
        XCTAssertEqual(frame?.payload, Data([0xB1]))
    }

    func testFinishOnDisconnectMediaStreamNeverCarriesFramesAcrossReconnect() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true,
                initialBackoff: .milliseconds(10), maxBackoff: .milliseconds(10)
            )
        )
        let scoped = await manager.makeMediaFrameStream(maxBufferedFrames: 4, finishOnDisconnect: true)
        let persistent = await manager.makeMediaFrameStream(maxBufferedFrames: 4)
        await manager.connect()
        let first = try await handshake(manager, transport: transport)
        first.push(json: Wire.streamSubscribed(streamId: 7))
        first.push(frame: try Wire.frame(streamId: 7, payload: [0x01], flags: .keyframe))
        let delivered = await waitForMetric(manager) { $0.deliveredMediaFrames == 1 }
        XCTAssertTrue(delivered)

        first.fail(with: URLError(.networkConnectionLost))
        let second = try await handshake(manager, transport: transport, taskIndex: 1)

        let drained = await collectMediaFrames(scoped)
        XCTAssertEqual(drained, [], "the scoped stream must finish and discard frames from socket 1")

        second.push(json: Wire.streamSubscribed(streamId: 7))
        second.push(frame: try Wire.frame(streamId: 7, payload: [0x02], flags: .keyframe))
        let secondDelivered = await waitForMetric(manager) { $0.deliveredMediaFrames == 2 }
        XCTAssertTrue(secondDelivered)

        let afterReconnect = await collectMediaFrames(scoped)
        XCTAssertEqual(afterReconnect, [])
        let resumed = await collectMediaFrames(persistent, limit: 1)
        XCTAssertEqual(resumed?.map(\.payload), [Data([0x02])])
        await manager.disconnect()
    }

    func testFinishOnDisconnectMediaStreamFinishesOnExplicitDisconnect() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let scoped = await manager.makeMediaFrameStream(maxBufferedFrames: 4, finishOnDisconnect: true)
        await manager.connect()
        _ = try await handshake(manager, transport: transport)
        await manager.disconnect()
        let drained = await collectMediaFrames(scoped)
        XCTAssertEqual(drained?.count, 0)
    }

    func testCancellingMediaConsumerEndsPendingReadAndStopsQueueing() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let receivedFirst = OSAllocatedUnfairLock(initialState: false)
        let finished = OSAllocatedUnfairLock(initialState: false)
        let consumer = Task {
            var iterator = mediaStream.makeAsyncIterator()
            let first = await iterator.next()
            receivedFirst.withLock { $0 = first != nil }
            let next = await iterator.next()
            finished.withLock { $0 = next == nil }
        }
        defer { consumer.cancel() }

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))
        let started = await waitUntil { receivedFirst.withLock { $0 } }
        XCTAssertTrue(started)
        consumer.cancel()
        let ended = await waitUntil { finished.withLock { $0 } }
        XCTAssertTrue(ended, "cancellation must release the consumer even when no frame is available")

        task.push(frame: try Wire.frame(streamId: 7))
        task.push(frame: try Wire.frame(streamId: 7))
        let processed = await waitForMetric(manager) { $0.deliveredMediaFrames == 3 }
        XCTAssertTrue(processed)
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 0)
        await manager.disconnect()
    }

    func testMediaFrameStreamOverflowIsTrackedPerStream() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 1)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(json: Wire.streamSubscribed(cameraId: "cam-porch-solar", streamId: 8))
        task.push(frame: try Wire.frame(streamId: 7, payload: [1], flags: .keyframe))
        task.push(frame: try Wire.frame(streamId: 7, payload: [2], flags: [])) // overflows stream 7
        let flooded = await waitForMetric(manager) { $0.droppedBackpressureFrames == 1 }
        XCTAssertTrue(flooded)

        var iterator = mediaStream.makeAsyncIterator()
        let drained = await iterator.next()
        XCTAssertEqual(drained?.payload, Data([1]))

        // Stream 8 never overflowed, so its delta is delivered even though stream 7 is waiting for a keyframe.
        task.push(frame: try Wire.frame(streamId: 8, payload: [3], flags: []))
        let other = await iterator.next()
        XCTAssertEqual(other?.header.streamId, 8)
        XCTAssertEqual(other?.header.flags, [])
        await manager.disconnect()
    }

    func testMediaFrameStreamMinimumBufferIsOneAndDefaultStreamStillGetsFrames() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        let mediaStream = await manager.makeMediaFrameStream(maxBufferedFrames: 0)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        for index in 0..<3 {
            task.push(frame: try Wire.frame(streamId: 7, payload: [UInt8(index)]))
        }
        let delivered = await waitForMetric(manager) { $0.deliveredMediaFrames == 3 }
        XCTAssertTrue(delivered)
        var iterator = mediaStream.makeAsyncIterator()
        let only = await iterator.next()
        XCTAssertEqual(only?.payload, Data([0]), "the oldest frame is kept; newer ones overflow")
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.droppedBackpressureFrames, 2)
        XCTAssertEqual(recorder.frames.count, 3, "includeMediaFrames defaults to true")
        await manager.disconnect()
    }

    // MARK: Malformed input tolerance

    func testMalformedBinaryAndUnknownJsonAreToleratedWithoutDroppingSocket() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        task.push(json: Wire.streamSubscribed(streamId: 7))
        task.push(frame: Data([0x57, 0x57, 0x01])) // truncated header
        var badMagic = try Wire.frame(streamId: 7)
        badMagic[0] = 0x00
        task.push(frame: badMagic)
        task.push(json: Wire.envelope(#"{"type":"future_message_kind","payload":{"x":1}}"#))
        task.push(json: "this is not json")
        task.push(frame: try Wire.frame(streamId: 7))

        let delivered = await waitUntil { recorder.frames.count == 1 && recorder.warnings.count == 4 }
        XCTAssertTrue(delivered, "frames=\(recorder.frames.count) warnings=\(recorder.warnings)")
        XCTAssertEqual(recorder.frames.first?.header.streamId, 7)
        XCTAssertTrue(recorder.warnings.contains { $0.contains("future_message_kind") })

        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.malformedFrames, 2)
        XCTAssertEqual(metrics.undecodableServerMessages, 2)
        XCTAssertEqual(metrics.deliveredMediaFrames, 1)

        let state = await manager.connectionState()
        XCTAssertEqual(state, .connected(hubVersion: "0.1.0", auth: .unconfigured))
        XCTAssertFalse(task.isCancelled)
        XCTAssertEqual(transport.tasks.count, 1)
        await manager.disconnect()
    }

    func testWarningsNeverEchoMessageBodies() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.push(json: #"{"message":{"type":"x","secret":"\#(exampleToken)"}}"#)
        let sawWarning = await waitUntil { !recorder.warnings.isEmpty }
        XCTAssertTrue(sawWarning)
        XCTAssertTrue(recorder.warnings.allSatisfy { !$0.contains(exampleToken) })
        await manager.disconnect()
    }

    // MARK: Sending

    func testSendBeforeConnectThrowsNotConnected() async throws {
        let manager = try makeManager(transport: FakeWebSocketTransport())
        do {
            try await manager.send(.unsubscribeEvents)
            XCTFail("expected notConnected")
        } catch let error as HubConnectionError {
            XCTAssertEqual(error, .notConnected)
        }
    }

    func testUnsubscribeStreamAndEventSubscriptionsSendExpectedMessages() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        try await manager.unsubscribeStream(cameraId: "cam-living-room", streamId: 7)
        try await manager.subscribeEvents(cameraIds: ["cam-living-room"])
        try await manager.unsubscribeEvents()
        let messages = task.sentEnvelopes.map(\.message)
        XCTAssertEqual(messages, [
            .unsubscribeStream(cameraId: "cam-living-room", streamId: 7),
            .subscribeEvents(cameraIds: ["cam-living-room"]),
            .unsubscribeEvents,
        ])
        let ids = task.sentEnvelopes.compactMap(\.requestId)
        XCTAssertEqual(Set(ids).count, 3)
        await manager.disconnect()
    }

    // MARK: Lifecycle

    func testDisconnectCancelsSocketAndReportsDisconnected() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.push(json: Wire.streamSubscribed(streamId: 7))
        _ = await waitUntil { task.sentTexts.isEmpty } // let the push drain
        _ = await waitForMetric(manager) { $0.receivedServerMessages >= 2 }

        await manager.disconnect()
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(task.closeCodes.first, .goingAway)
        let state = await manager.connectionState()
        XCTAssertEqual(state, .disconnected)
        let active = await manager.activeStreamIds()
        XCTAssertTrue(active.isEmpty)

        // A stale failure from the old socket must not resurrect anything.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.tasks.count, 1)
        let after = await manager.connectionState()
        XCTAssertEqual(after, .disconnected)
    }

    func testConnectIsIdempotentWhileActive() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        await manager.connect()
        _ = try await transport.waitForTask()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.tasks.count, 1)
        await manager.disconnect()
    }

    func testKeepalivePingsAreSentAfterHello() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(keepaliveInterval: .milliseconds(30), autoReconnect: false)
        )
        await manager.connect()
        let task = try await handshake(manager, transport: transport)

        let pinged = await waitUntil {
            task.sentEnvelopes.filter { if case .ping = $0.message { true } else { false } }.count >= 2
        }
        XCTAssertTrue(pinged)
        let metrics = await manager.metrics()
        XCTAssertGreaterThanOrEqual(metrics.pingsSent, 2)
        await manager.disconnect()

        let countAfterDisconnect = task.sentTexts.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(task.sentTexts.count, countAfterDisconnect)
    }

    func testAutoReconnectWithBackoffReplacesSocketAndClearsStreams() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            token: exampleToken,
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true,
                initialBackoff: .milliseconds(10), maxBackoff: .milliseconds(40)
            )
        )
        let recorder = EventRecorder(stream: await manager.makeEventStream())
        await manager.connect()
        let first = try await handshake(manager, transport: transport)
        first.push(json: Wire.streamSubscribed(streamId: 7))
        _ = await waitForMetric(manager) { $0.receivedServerMessages >= 2 }

        first.fail(with: URLError(.networkConnectionLost))
        let second = try await transport.waitForTask(at: 1)
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(
            transport.requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer \(exampleToken)"
        )
        let active = await manager.activeStreamIds()
        XCTAssertTrue(active.isEmpty, "stream ids from the old connection must be invalidated")

        // A frame for the old stream id must not be delivered on the new connection until re-subscribed.
        second.push(json: Wire.hello())
        second.push(frame: try Wire.frame(streamId: 7))
        let recovered = await waitForState(manager) { if case .connected = $0 { true } else { false } }
        XCTAssertTrue(recovered)
        _ = await waitForMetric(manager) { $0.droppedUnsubscribedFrames >= 1 }
        XCTAssertTrue(recorder.frames.isEmpty)

        XCTAssertTrue(recorder.states.contains { if case .reconnecting(attempt: 1, _) = $0 { true } else { false } })
        let metrics = await manager.metrics()
        XCTAssertEqual(metrics.reconnectAttempts, 1)
        await manager.disconnect()
    }

    func testReconnectDisabledFailsOnConnectionLoss() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.fail(with: URLError(.networkConnectionLost))
        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.tasks.count, 1)
    }

    func testMaxReconnectAttemptsEventuallyFails() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(
            transport: transport,
            configuration: HubConnectionConfiguration(
                keepaliveInterval: .zero, autoReconnect: true,
                initialBackoff: .milliseconds(5), maxBackoff: .milliseconds(5), maxReconnectAttempts: 2
            )
        )
        await manager.connect()
        for index in 0..<3 {
            let task = try await transport.waitForTask(at: index)
            task.fail(with: URLError(.cannotConnectToHost))
        }
        let failed = await waitForState(manager) { if case .failed = $0 { true } else { false } }
        XCTAssertTrue(failed)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.tasks.count, 3)
    }

    func testBackoffDelayGrowsExponentiallyAndCaps() {
        let configuration = HubConnectionConfiguration(
            initialBackoff: .seconds(1), maxBackoff: .seconds(10), backoffMultiplier: 2
        )
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 1), .seconds(1))
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 2), .seconds(2))
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 3), .seconds(4))
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 4), .seconds(8))
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 5), .seconds(10))
        XCTAssertEqual(configuration.backoffDelay(forAttempt: 50), .seconds(10))
        XCTAssertEqual(HubConnectionConfiguration().keepaliveInterval, .seconds(25))
    }

    func testAuthStateChangeUpdatesConnectedState() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        let task = try await handshake(manager, transport: transport)
        task.push(json: Wire.envelope(
            #"{"type":"auth_state_changed","auth":{"state":"authenticated"},"bridge_connected":true,"updated_at_ms":1767225600000}"#
        ))
        let updated = await waitForState(manager) {
            $0 == .connected(hubVersion: "0.1.0", auth: .authenticated(sessionExpiresAtMs: nil, authenticatedAtMs: nil))
        }
        XCTAssertTrue(updated)
        await manager.disconnect()
    }

    func testEventStreamsAreIndependentAndYieldCurrentState() async throws {
        let transport = FakeWebSocketTransport()
        let manager = try makeManager(transport: transport)
        await manager.connect()
        _ = try await handshake(manager, transport: transport)

        let late = EventRecorder(stream: await manager.makeEventStream())
        let sawState = await waitUntil { !late.states.isEmpty }
        XCTAssertTrue(sawState)
        XCTAssertEqual(late.states.first, .connected(hubVersion: "0.1.0", auth: .unconfigured))
        await manager.disconnect()
    }
}
