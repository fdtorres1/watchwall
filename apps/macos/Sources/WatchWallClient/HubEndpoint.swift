import Foundation

public enum HubEndpointError: Error, Sendable, Equatable {
    case empty
    case malformed
    case unsupportedScheme(String)
    case missingHost
    case invalidPort
    /// `user:password@host` style URLs are rejected so secrets never end up in settings or logs.
    case credentialsNotAllowed
}

extension HubEndpointError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .empty: "Enter the hub address."
        case .malformed: "The hub address is not a valid URL."
        case let .unsupportedScheme(scheme): "Unsupported URL scheme \"\(scheme)\"; use http or https."
        case .missingHost: "The hub address has no host."
        case .invalidPort: "The hub address has an invalid port."
        case .credentialsNotAllowed: "Do not put credentials in the hub address; use the bearer token field."
        }
    }
}

/// A validated WatchWall hub location (scheme, host, optional port and base path).
///
/// Encodes/decodes as a single URL string and is always valid once constructed: the base, REST, and WebSocket
/// URLs are built and verified once in ``parse(_:)`` so no accessor ever falls back to a different host.
public struct HubEndpoint: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    public let scheme: String
    /// Lowercased host without IPv6 brackets.
    public let host: String
    /// Explicit port, if one was given.
    public let port: Int?
    /// Percent-encoded base path with a leading `/`, or empty.
    public let basePath: String

    /// `<scheme>://<host>[:<port>]<basePath>`
    public let baseURL: URL
    /// `<base>/api/v1`
    public let restBaseURL: URL
    /// `ws://` or `wss://` plus `<base>/ws`.
    public let webSocketURL: URL

    public static let localhostDefault: HubEndpoint = {
        do {
            return try make(scheme: "http", host: "127.0.0.1", port: 8791, basePath: "")
        } catch {
            preconditionFailure("The built-in localhost hub endpoint must be valid.")
        }
    }()

    private init(
        scheme: String, host: String, port: Int?, basePath: String,
        baseURL: URL, restBaseURL: URL, webSocketURL: URL
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.basePath = basePath
        self.baseURL = baseURL
        self.restBaseURL = restBaseURL
        self.webSocketURL = webSocketURL
    }

    // MARK: Parsing

    /// Parses user input such as `http://127.0.0.1:8791`, `[::1]:8791`, `hub.watchwall.example:8443`,
    /// or `https://hub.watchwall.example:8443/base`.
    ///
    /// Input without a scheme defaults to `http` for loopback hosts (`localhost`, `127.0.0.1`, `::1`) and to
    /// `https` for every other host, so a bare remote address never silently becomes plaintext. A remote hub
    /// reachable only over plaintext must be spelled `http://...` and is reported by ``isInsecureRemote``.
    /// Query strings and fragments are discarded. Hosts containing percent-escapes, delimiters, whitespace,
    /// or non-ASCII characters are rejected as ``HubEndpointError/malformed``.
    public static func parse(_ raw: String) throws -> HubEndpoint {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw HubEndpointError.empty }

        let hasScheme: Bool
        // Placeholder only used to parse the authority when the input carries no scheme.
        var schemeText = "http"
        var rest = trimmed
        if let range = trimmed.range(of: "://") {
            hasScheme = true
            schemeText = String(trimmed[..<range.lowerBound])
            rest = String(trimmed[range.upperBound...])
        } else {
            hasScheme = false
        }
        while rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.isEmpty else { throw HubEndpointError.missingHost }

        if !hasScheme, looksLikeBareIPv6(rest) {
            rest = "[\(rest)]"
        }

        guard let components = URLComponents(string: "\(schemeText)://\(rest)") else {
            throw HubEndpointError.malformed
        }

        var scheme = (components.scheme ?? "").lowercased()
        if hasScheme {
            guard scheme == "http" || scheme == "https" else {
                throw HubEndpointError.unsupportedScheme(scheme)
            }
        }
        guard components.user == nil, components.password == nil else {
            throw HubEndpointError.credentialsNotAllowed
        }

        guard let encodedHost = components.percentEncodedHost, !encodedHost.isEmpty else {
            throw HubEndpointError.missingHost
        }
        guard isSafeEncodedHost(encodedHost) else { throw HubEndpointError.malformed }
        var host = encodedHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty else { throw HubEndpointError.missingHost }

        if !hasScheme {
            scheme = isLoopbackHost(host) ? "http" : "https"
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw HubEndpointError.invalidPort
        }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        if !path.isEmpty, !path.hasPrefix("/") { path = "/" + path }

        return try make(scheme: scheme, host: host, port: components.port, basePath: path)
    }

    private static func looksLikeBareIPv6(_ text: String) -> Bool {
        text.filter { $0 == ":" }.count >= 2
            && text.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
    }

    /// Accepts a percent-encoded host only if it is plain ASCII with no escapes, delimiters, whitespace,
    /// or control characters; brackets are allowed solely around an IPv6 literal.
    private static func isSafeEncodedHost(_ encoded: String) -> Bool {
        let forbidden = Set("%/\\@?#")
        var body = Substring(encoded)
        if body.hasPrefix("[") {
            guard body.hasSuffix("]"), body.count > 2 else { return false }
            body = body.dropFirst().dropLast()
            guard body.contains(":"), body.allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else {
                return false
            }
        }
        for scalar in body.unicodeScalars {
            guard scalar.isASCII,
                  !CharacterSet.whitespacesAndNewlines.contains(scalar),
                  !CharacterSet.controlCharacters.contains(scalar),
                  !CharacterSet.illegalCharacters.contains(scalar),
                  !forbidden.contains(Character(scalar)),
                  scalar != "[", scalar != "]" else { return false }
        }
        return true
    }

    /// `URLComponents.percentEncodedPath` traps on malformed input, so verify before assigning it.
    private static func isValidPercentEncodedPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%") {
                guard index + 2 < bytes.count,
                      Character(UnicodeScalar(bytes[index + 1])).isHexDigit,
                      Character(UnicodeScalar(bytes[index + 2])).isHexDigit else { return false }
                index += 3
            } else {
                guard byte < 0x80, CharacterSet.urlPathAllowed.contains(UnicodeScalar(byte)) else { return false }
                index += 1
            }
        }
        return true
    }

    /// Builds the canonical URLs directly with `URLComponents` and verifies each round-trips to the same
    /// scheme, host, port, and path. Never falls back to another URL.
    private static func make(scheme: String, host: String, port: Int?, basePath: String) throws -> HubEndpoint {
        guard isValidPercentEncodedPath(basePath) else { throw HubEndpointError.malformed }
        let authorityHost = host.contains(":") ? "[\(host)]" : host

        func build(scheme: String, suffix: String) throws -> URL {
            var components = URLComponents()
            components.scheme = scheme
            components.host = authorityHost
            components.port = port
            components.percentEncodedPath = basePath + suffix
            guard let url = components.url,
                  let check = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  check.scheme == scheme,
                  check.host?.lowercased() == authorityHost,
                  check.port == port,
                  check.percentEncodedPath == basePath + suffix,
                  check.user == nil, check.password == nil,
                  check.query == nil, check.fragment == nil else {
                throw HubEndpointError.malformed
            }
            return url
        }

        return HubEndpoint(
            scheme: scheme, host: host, port: port, basePath: basePath,
            baseURL: try build(scheme: scheme, suffix: ""),
            restBaseURL: try build(scheme: scheme, suffix: "/api/v1"),
            webSocketURL: try build(scheme: scheme == "https" ? "wss" : "ws", suffix: "/ws")
        )
    }

    // MARK: Derived values

    /// The port that will actually be used on the wire.
    public var effectivePort: Int {
        port ?? (scheme == "https" ? 443 : 80)
    }

    static func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    public var isLoopback: Bool {
        Self.isLoopbackHost(host)
    }

    /// `true` for `https` / `wss`.
    public var usesTLS: Bool { scheme == "https" }

    /// A non-loopback hub addressed over plaintext `http` / `ws`. Bearer tokens and video would cross the
    /// network unencrypted, so clients refuse it unless the caller explicitly opts in.
    public var isInsecureRemote: Bool { !isLoopback && scheme == "http" }

    /// Non-loopback hubs require `Authorization: Bearer` per `docs/PROTOCOL.md` section 4.
    public var requiresBearerAuthHint: Bool {
        !isLoopback
    }

    /// `host` as it appears in a URL authority (IPv6 literals are bracketed).
    private var bracketedHost: String {
        host.contains(":") ? "[\(host)]" : host
    }

    /// Stable, secret-free key used to store this hub's bearer token: `scheme://host:port<basePath>`.
    ///
    /// The normalized base path is included so distinct hubs behind one reverse proxy never share a slot.
    public var keychainAccount: String {
        "\(scheme)://\(bracketedHost):\(effectivePort)\(basePath)"
    }

    public var displayString: String { baseURL.absoluteString }

    public var description: String { displayString }

    // MARK: Codable (single string)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            self = try Self.parse(raw)
        } catch {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid hub endpoint"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(displayString)
    }
}

/// Persists the last-used hub URL (non-secret) in `UserDefaults`. Never stores tokens.
///
/// Holds only a suite name (not a `UserDefaults` instance) so the type stays `Sendable`.
public struct HubEndpointSettingsStore: Sendable {
    public static let defaultKey = "com.watchwall.hub.lastEndpoint"

    private let suiteName: String?
    private let key: String

    /// - Parameter suiteName: `nil` uses `UserDefaults.standard`; tests pass an ephemeral suite.
    public init(suiteName: String? = nil, key: String = HubEndpointSettingsStore.defaultKey) {
        self.suiteName = suiteName
        self.key = key
    }

    private var defaults: UserDefaults {
        suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    public func loadLastEndpointString() -> String? {
        defaults.string(forKey: key)
    }

    /// The saved endpoint, or `nil` if nothing is saved or the stored string no longer parses.
    public func loadLastEndpoint() -> HubEndpoint? {
        guard let raw = loadLastEndpointString() else { return nil }
        return try? HubEndpoint.parse(raw)
    }

    public func save(_ endpoint: HubEndpoint) {
        defaults.set(endpoint.displayString, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }
}
