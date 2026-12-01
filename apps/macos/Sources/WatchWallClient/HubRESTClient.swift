import Foundation
import WatchWallProtocol
import os

/// Enforces the plaintext-transport policy on HTTP redirects, for both REST requests and WebSocket upgrades.
///
/// A redirect is refused (and ``didBlockInsecureRedirect`` set) when its target cannot be validated, would reach a
/// remote plaintext hub without opt-in, or downgrades a TLS request to plaintext. An allowed redirect keeps
/// authorization only at the original origin (scheme, host, and port) within the hub's base path.
///
/// TLS is sticky across the whole redirect chain: once the original request or any earlier hop used `https`/`wss`,
/// no later hop may return to plaintext, even through loopback (`http` -> `https` -> `http` is a downgrade).
///
/// Create one instance per request/task; its state only ever moves one way (blocked and TLS-seen are never cleared).
final class HubRedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private struct State: Sendable {
        var rejectionError: HubClientError?
        var everUsedTLS: Bool
    }

    private let allowInsecureRemoteTransport: Bool
    private let allowRedirects: Bool
    private let originalEndpoint: HubEndpoint?
    private let originalBasePath: String
    private let state: OSAllocatedUnfairLock<State>

    init(
        allowInsecureRemoteTransport: Bool,
        originalURL: URL?,
        allowRedirects: Bool = true,
        originalBasePath: String? = nil
    ) {
        self.allowInsecureRemoteTransport = allowInsecureRemoteTransport
        self.allowRedirects = allowRedirects
        let original = originalURL.flatMap(Self.endpoint(for:))
        self.originalEndpoint = original
        self.originalBasePath = originalBasePath ?? original?.basePath ?? ""
        self.state = OSAllocatedUnfairLock(initialState: State(everUsedTLS: original?.usesTLS ?? false))
        super.init()
    }

    var rejectionError: HubClientError? { state.withLock { $0.rejectionError } }
    var didBlockInsecureRedirect: Bool { rejectionError == .insecureTransportNotAllowed }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard allowRedirects else {
            reject(completionHandler, error: .transport("Authentication challenge requests cannot follow HTTP redirects."))
            return
        }
        // The hop we are redirected *from* may itself have been TLS (an intermediate hop we already followed).
        if let responseScheme = response.url?.scheme?.lowercased(), responseScheme == "https" || responseScheme == "wss" {
            state.withLock { $0.everUsedTLS = true }
        }
        guard let destinationURL = request.url,
              let destination = Self.endpoint(for: destinationURL),
              let original = originalEndpoint else {
            reject(completionHandler)
            return
        }
        if destination.isInsecureRemote, !allowInsecureRemoteTransport {
            reject(completionHandler)
            return
        }
        let downgrade = state.withLock { state -> Bool in
            if state.everUsedTLS, !destination.usesTLS { return true }
            if destination.usesTLS { state.everUsedTLS = true }
            return false
        }
        if downgrade {
            reject(completionHandler)
            return
        }

        var redirected = request
        let sameOrigin = original.scheme == destination.scheme
            && original.host == destination.host
            && original.effectivePort == destination.effectivePort
        if !sameOrigin || !isWithinBasePath(destination.basePath) {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }

    private func isWithinBasePath(_ path: String) -> Bool {
        if originalBasePath.isEmpty { return true }
        guard path == originalBasePath || path.hasPrefix(originalBasePath + "/"),
              let decodedPath = path.removingPercentEncoding else { return false }
        return !decodedPath.contains("\\") && !decodedPath.split(separator: "/").contains("..")
    }

    private func reject(
        _ completionHandler: @Sendable (URLRequest?) -> Void,
        error: HubClientError = .insecureTransportNotAllowed
    ) {
        state.withLock { $0.rejectionError = error }
        completionHandler(nil)
    }

    /// Maps `ws`/`wss` to `http`/`https` because ``HubEndpoint/parse(_:)`` only understands the latter.
    ///
    /// Requires a real authority (`scheme://host`): hostless forms such as `https:/path` or `https:foo` are rejected
    /// here, because ``HubEndpoint/parse(_:)`` would otherwise read the scheme word itself as a hostname.
    private static func endpoint(for url: URL) -> HubEndpoint? {
        var text = url.absoluteString
        let lowered = text.lowercased()
        guard url.host != nil,
              ["http://", "https://", "ws://", "wss://"].contains(where: { lowered.hasPrefix($0) }) else {
            return nil
        }
        if let range = text.range(of: "ws://", options: [.anchored, .caseInsensitive]) {
            text.replaceSubrange(range, with: "http://")
        } else if let range = text.range(of: "wss://", options: [.anchored, .caseInsensitive]) {
            text.replaceSubrange(range, with: "https://")
        }
        return try? HubEndpoint.parse(text)
    }
}

/// Failure modes of ``HubRESTClient``. Messages never include bearer tokens.
public enum HubClientError: Error, Sendable, Equatable {
    /// The request was rejected locally before being sent (bad camera id, unencodable body, ...).
    case invalidRequest(String)
    /// The response was not an HTTP response.
    case invalidResponse
    /// HTTP 401. Carries the decoded `ApiError` body when the hub sent one.
    case unauthorized(ApiError?)
    /// Any other non-2xx response.
    case http(statusCode: Int, apiError: ApiError?)
    /// A 2xx body that did not decode to the expected type.
    case decoding(String)
    /// Network-level failure (connection refused, TLS, timeout, ...).
    case transport(String)
    /// The bearer token could not be read from the ``TokenStore``.
    case tokenStore(String)
    /// The hub is remote and addressed over plaintext `http://`, and the caller has not opted in.
    case insecureTransportNotAllowed
}

extension HubClientError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .invalidRequest(message): message
        case .invalidResponse: "The hub returned a non-HTTP response."
        case let .unauthorized(error): error?.message ?? "The hub rejected the bearer token."
        case let .http(statusCode, error): error?.message ?? "The hub returned HTTP \(statusCode)."
        case let .decoding(message): "Unexpected hub response: \(message)"
        case let .transport(message): message
        case let .tokenStore(message): message
        case .insecureTransportNotAllowed:
            "Plaintext HTTP is disabled for remote hubs. Use https:// or explicitly allow plaintext for a private VPN/Tailscale link."
        }
    }
}

/// Typed client for the hub REST API (`docs/PROTOCOL.md` section 4).
///
/// A bearer token is attached automatically when ``TokenStore`` holds a non-empty token for
/// `endpoint.keychainAccount`. Nothing in this type logs requests, headers, or bodies.
public struct HubRESTClient: Sendable {
    public let endpoint: HubEndpoint
    /// When `false` (the default), requests to a remote hub over plaintext `http://` fail with
    /// ``HubClientError/insecureTransportNotAllowed`` before any header (including the bearer token) is built.
    public let allowInsecureRemoteTransport: Bool
    private let session: URLSession
    private let tokenStore: any TokenStore

    private static let defaultSession = URLSession(configuration: makeDefaultConfiguration())

    public static func makeDefaultConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    /// - Parameters:
    ///   - session: Injectable for tests. Defaults to a shared ephemeral session.
    ///   - allowInsecureRemoteTransport: Opt in to plaintext `http://` for a non-loopback hub (private VPN/LAN).
    public init(
        endpoint: HubEndpoint,
        tokenStore: any TokenStore,
        session: URLSession? = nil,
        allowInsecureRemoteTransport: Bool = false
    ) {
        self.endpoint = endpoint
        self.tokenStore = tokenStore
        self.session = session ?? Self.defaultSession
        self.allowInsecureRemoteTransport = allowInsecureRemoteTransport
    }

    /// Creates a dedicated session from `configuration` (e.g. one whose `protocolClasses` contains a stub).
    public init(
        endpoint: HubEndpoint,
        tokenStore: any TokenStore,
        configuration: URLSessionConfiguration,
        allowInsecureRemoteTransport: Bool = false
    ) {
        self.init(
            endpoint: endpoint,
            tokenStore: tokenStore,
            session: URLSession(configuration: configuration),
            allowInsecureRemoteTransport: allowInsecureRemoteTransport
        )
    }

    // MARK: - Endpoints

    public func health() async throws -> HealthResponse {
        try await call(.get, ["health"])
    }

    public func listCameras() async throws -> CameraListResponse {
        try await call(.get, ["cameras"])
    }

    /// The most recent cached JPEG bytes (does not wake a sleeping camera).
    public func fetchSnapshot(cameraId: String) async throws -> Data {
        let request = try makeRequest(
            .get, ["cameras", try Self.validated(cameraId: cameraId), "snapshot"], accept: "image/jpeg"
        )
        return try await execute(request)
    }

    /// Fetches image bytes from a hub-provided path, such as an event thumbnail.
    public func fetchRelativeImage(path: String) async throws -> Data {
        if endpoint.isInsecureRemote, !allowInsecureRemoteTransport {
            throw HubClientError.insecureTransportNotAllowed
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters).union(.illegalCharacters)
        let pathAndQuery = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("#"), !path.contains("://"),
              path.rangeOfCharacter(from: forbidden) == nil,
              let rawPath = pathAndQuery.first, !rawPath.split(separator: "/").contains(".."),
              let relativeURL = URL(string: path, encodingInvalidCharacters: false),
              let relative = URLComponents(url: relativeURL, resolvingAgainstBaseURL: false),
              relative.percentEncodedPath == rawPath,
              let decodedPath = relative.percentEncodedPath.removingPercentEncoding,
              !decodedPath.contains("\\"),
              !decodedPath.split(separator: "/").contains("..") else {
            throw HubClientError.invalidRequest("Invalid relative image path.")
        }

        let baseURL = endpoint.baseURL
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw HubClientError.invalidRequest("Invalid hub URL.")
        }
        let imagePath = relative.percentEncodedPath
        let basePath = endpoint.basePath
        if basePath.isEmpty || imagePath == basePath || imagePath.hasPrefix(basePath + "/") {
            components.percentEncodedPath = imagePath
        } else {
            components.percentEncodedPath = basePath + imagePath
        }
        components.percentEncodedQuery = relative.percentEncodedQuery
        guard let url = components.url,
              url.scheme == baseURL.scheme, url.host == baseURL.host, url.port == baseURL.port,
              url.user == nil, url.password == nil, url.fragment == nil else {
            throw HubClientError.invalidRequest("Invalid relative image URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = Method.get.rawValue
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        if let token = try loadBearerToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return try await execute(request)
    }

    public func refreshSnapshot(cameraId: String) async throws -> SnapshotRefreshResponse {
        try await call(.post, ["cameras", try Self.validated(cameraId: cameraId), "snapshot"])
    }

    public func startStream(_ request: StreamStartRequest) async throws -> StreamStartResponse {
        try await call(.post, ["cameras", try Self.validated(cameraId: request.cameraId), "stream", "start"], body: request)
    }

    public func stopStream(_ request: StreamStopRequest) async throws -> StreamStopResponse {
        try await call(.post, ["cameras", try Self.validated(cameraId: request.cameraId), "stream", "stop"], body: request)
    }

    public func sendPtz(_ request: PtzCommandRequest) async throws -> PtzCommandResponse {
        try await call(.post, ["cameras", try Self.validated(cameraId: request.cameraId), "ptz"], body: request)
    }

    public func listEvents(_ query: EventQuery) async throws -> EventListResponse {
        var items: [URLQueryItem] = []
        if let value = query.cameraId { items.append(URLQueryItem(name: "camera_id", value: value)) }
        if let value = query.kind { items.append(URLQueryItem(name: "kind", value: value.rawValue)) }
        if let value = query.sinceMs { items.append(URLQueryItem(name: "since_ms", value: String(value))) }
        if let value = query.untilMs { items.append(URLQueryItem(name: "until_ms", value: String(value))) }
        if let value = query.limit { items.append(URLQueryItem(name: "limit", value: String(value))) }
        if let value = query.cursor { items.append(URLQueryItem(name: "cursor", value: value)) }
        return try await call(.get, ["events"], query: items)
    }

    public func listRecordings(_ request: SdRecordingListRequest) async throws -> SdRecordingListResponse {
        var items: [URLQueryItem] = []
        if let value = request.fromMs { items.append(URLQueryItem(name: "from_ms", value: String(value))) }
        if let value = request.toMs { items.append(URLQueryItem(name: "to_ms", value: String(value))) }
        if let value = request.limit { items.append(URLQueryItem(name: "limit", value: String(value))) }
        return try await call(
            .get, ["cameras", try Self.validated(cameraId: request.cameraId), "recordings"], query: items
        )
    }

    public func startPlayback(_ request: SdPlaybackStartRequest) async throws -> SdPlaybackSession {
        try await call(.post, ["cameras", try Self.validated(cameraId: request.cameraId), "playback", "start"], body: request)
    }

    /// `204 No Content` on success.
    public func stopPlayback(_ request: SdPlaybackStopRequest) async throws {
        let urlRequest = try makeRequest(
            .post,
            ["cameras", try Self.validated(cameraId: request.cameraId), "playback", "stop"],
            body: try encode(request)
        )
        _ = try await execute(urlRequest)
    }

    public func authStatus() async throws -> AuthStatusResponse {
        try await call(.get, ["auth", "status"])
    }

    public func submitAuthChallenge(_ submission: AuthChallengeSubmission) async throws -> AuthChallengeResponse {
        let request = try makeRequest(.post, ["auth", "challenge"], body: try encode(submission))
        return try decode(try await execute(request, allowRedirects: false))
    }

    // MARK: - Plumbing

    private enum Method: String {
        case get = "GET"
        case post = "POST"
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/")
        return set
    }()

    private static let queryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private static func validated(cameraId: String) throws -> String {
        guard !cameraId.isEmpty, cameraId != ".", cameraId != ".." else {
            throw HubClientError.invalidRequest("Invalid camera id.")
        }
        return cameraId
    }

    private func encode<Body: Encodable>(_ body: Body) throws -> Data {
        do {
            return try WatchWallJSON.makeEncoder().encode(body)
        } catch {
            throw HubClientError.invalidRequest("The request body could not be encoded.")
        }
    }

    private func call<Response: Decodable>(
        _ method: Method,
        _ path: [String],
        query: [URLQueryItem] = []
    ) async throws -> Response {
        let request = try makeRequest(method, path, query: query)
        return try decode(try await execute(request))
    }

    private func call<Response: Decodable, Body: Encodable>(
        _ method: Method,
        _ path: [String],
        query: [URLQueryItem] = [],
        body: Body
    ) async throws -> Response {
        let request = try makeRequest(method, path, query: query, body: try encode(body))
        return try decode(try await execute(request))
    }

    private func makeRequest(
        _ method: Method,
        _ path: [String],
        query: [URLQueryItem] = [],
        body: Data? = nil,
        accept: String = "application/json"
    ) throws -> URLRequest {
        // Must stay first: no token read, header, or network I/O may happen for a refused plaintext hub.
        if endpoint.isInsecureRemote, !allowInsecureRemoteTransport {
            throw HubClientError.insecureTransportNotAllowed
        }
        guard var components = URLComponents(url: endpoint.restBaseURL, resolvingAgainstBaseURL: false) else {
            throw HubClientError.invalidRequest("Invalid hub URL.")
        }
        let escaped = path.map { $0.addingPercentEncoding(withAllowedCharacters: Self.pathSegmentAllowed) ?? $0 }
        components.percentEncodedPath = components.percentEncodedPath + "/" + escaped.joined(separator: "/")
        if !query.isEmpty {
            components.percentEncodedQueryItems = query.map { item in
                URLQueryItem(
                    name: item.name,
                    value: item.value?.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed)
                )
            }
        }
        guard let url = components.url else {
            throw HubClientError.invalidRequest("Invalid request URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method.rawValue
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        if let token = try loadBearerToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func loadBearerToken() throws -> String? {
        let stored: String?
        do {
            stored = try tokenStore.loadToken(for: endpoint.keychainAccount)
        } catch {
            throw HubClientError.tokenStore("The stored bearer token could not be read.")
        }
        guard let token = stored?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            return nil
        }
        return token
    }

    private func execute(_ request: URLRequest, allowRedirects: Bool = true) async throws -> Data {
        let data: Data
        let response: URLResponse
        // One delegate per request so the redirect policy and any refusal apply only to this request.
        let redirectDelegate = HubRedirectPolicyDelegate(
            allowInsecureRemoteTransport: allowInsecureRemoteTransport,
            originalURL: request.url,
            allowRedirects: allowRedirects,
            originalBasePath: endpoint.basePath
        )
        do {
            (data, response) = try await session.data(for: request, delegate: redirectDelegate)
        } catch {
            if let rejection = redirectDelegate.rejectionError { throw rejection }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw HubClientError.transport(error.localizedDescription)
        }
        if let rejection = redirectDelegate.rejectionError { throw rejection }
        guard let http = response as? HTTPURLResponse else {
            throw HubClientError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let apiError = try? WatchWallJSON.makeDecoder().decode(ApiError.self, from: data)
            if http.statusCode == 401 {
                throw HubClientError.unauthorized(apiError)
            }
            throw HubClientError.http(statusCode: http.statusCode, apiError: apiError)
        }
        return data
    }

    private func decode<Response: Decodable>(_ data: Data) throws -> Response {
        do {
            return try WatchWallJSON.makeDecoder().decode(Response.self, from: data)
        } catch let error as DecodingError {
            throw HubClientError.decoding(Self.summary(of: error))
        } catch {
            throw HubClientError.decoding("The response body could not be decoded.")
        }
    }

    private static func summary(of error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map(\.stringValue).joined(separator: ".")
        }
        switch error {
        case let .keyNotFound(key, context):
            return "missing key \"\(key.stringValue)\" at \(path(context))"
        case let .typeMismatch(_, context), let .valueNotFound(_, context), let .dataCorrupted(context):
            return "invalid value at \(path(context))"
        @unknown default:
            return "decoding failed"
        }
    }
}
