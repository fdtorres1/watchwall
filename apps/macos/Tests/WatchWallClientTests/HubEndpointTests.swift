import Foundation
import XCTest
@testable import WatchWallClient

final class HubEndpointTests: XCTestCase {
    func testLocalhostDefault() {
        let endpoint = HubEndpoint.localhostDefault
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "http://127.0.0.1:8791/api/v1")
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "ws://127.0.0.1:8791/ws")
        XCTAssertTrue(endpoint.isLoopback)
        XCTAssertFalse(endpoint.requiresBearerAuthHint)
        XCTAssertEqual(endpoint.keychainAccount, "http://127.0.0.1:8791")
        XCTAssertEqual(try HubEndpoint.parse("http://127.0.0.1:8791"), endpoint)
    }

    func testLanIPv4() throws {
        let endpoint = try HubEndpoint.parse("http://192.0.2.10:8791")
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "http://192.0.2.10:8791/api/v1")
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "ws://192.0.2.10:8791/ws")
        XCTAssertFalse(endpoint.isLoopback)
        XCTAssertTrue(endpoint.requiresBearerAuthHint)
        XCTAssertEqual(endpoint.keychainAccount, "http://192.0.2.10:8791")
        XCTAssertFalse(endpoint.usesTLS)
        XCTAssertTrue(endpoint.isInsecureRemote)
    }

    func testIPv6Loopback() throws {
        let endpoint = try HubEndpoint.parse("[::1]:8791")
        XCTAssertEqual(endpoint.scheme, "http")
        XCTAssertEqual(endpoint.host, "::1")
        XCTAssertEqual(endpoint.port, 8791)
        XCTAssertTrue(endpoint.isLoopback)
        XCTAssertFalse(endpoint.requiresBearerAuthHint)
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "http://[::1]:8791/api/v1")
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "ws://[::1]:8791/ws")
        XCTAssertEqual(endpoint.keychainAccount, "http://[::1]:8791")
    }

    func testBracketedIPv6WithSchemeAndBareIPv6() throws {
        XCTAssertEqual(try HubEndpoint.parse("http://[::1]:8791"), try HubEndpoint.parse("[::1]:8791"))
        let bare = try HubEndpoint.parse("::1")
        XCTAssertEqual(bare.host, "::1")
        XCTAssertTrue(bare.isLoopback)
        XCTAssertEqual(bare.keychainAccount, "http://[::1]:80")
    }

    func testHttpsRemoteHostnameWithPort() throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        XCTAssertEqual(endpoint.scheme, "https")
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "https://hub.watchwall.example:8443/api/v1")
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "wss://hub.watchwall.example:8443/ws")
        XCTAssertFalse(endpoint.isLoopback)
        XCTAssertTrue(endpoint.requiresBearerAuthHint)
        XCTAssertEqual(endpoint.keychainAccount, "https://hub.watchwall.example:8443")
        XCTAssertTrue(endpoint.usesTLS)
        XCTAssertFalse(endpoint.isInsecureRemote)
    }

    func testHttpsDefaultPort() throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example")
        XCTAssertNil(endpoint.port)
        XCTAssertEqual(endpoint.effectivePort, 443)
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "https://hub.watchwall.example/api/v1")
        XCTAssertEqual(endpoint.keychainAccount, "https://hub.watchwall.example:443")
    }

    func testBareRemoteHostDefaultsToHttps() throws {
        let endpoint = try HubEndpoint.parse("hub.watchwall.example:8791")
        XCTAssertEqual(endpoint.scheme, "https")
        XCTAssertEqual(endpoint.host, "hub.watchwall.example")
        XCTAssertEqual(endpoint.port, 8791)
        XCTAssertTrue(endpoint.usesTLS)
        XCTAssertFalse(endpoint.isInsecureRemote)
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "wss://hub.watchwall.example:8791/ws")

        let mdns = try HubEndpoint.parse("watchwall-hub.local:8791")
        XCTAssertFalse(mdns.isLoopback)
        XCTAssertEqual(mdns.scheme, "https")
        XCTAssertEqual(mdns.webSocketURL.absoluteString, "wss://watchwall-hub.local:8791/ws")

        let lan = try HubEndpoint.parse("192.0.2.10:8791")
        XCTAssertEqual(lan.scheme, "https")
        XCTAssertEqual(lan.restBaseURL.absoluteString, "https://192.0.2.10:8791/api/v1")
    }

    func testBareLoopbackHostsDefaultToHttp() throws {
        let local = try HubEndpoint.parse("localhost:8791")
        XCTAssertEqual(local.scheme, "http")
        XCTAssertEqual(local.restBaseURL.absoluteString, "http://localhost:8791/api/v1")
        XCTAssertTrue(local.isLoopback)
        XCTAssertFalse(local.isInsecureRemote)

        XCTAssertEqual(try HubEndpoint.parse("127.0.0.1:8791").scheme, "http")
        XCTAssertEqual(try HubEndpoint.parse("[::1]:8791").scheme, "http")
        XCTAssertEqual(try HubEndpoint.parse("::1").scheme, "http")
        XCTAssertEqual(try HubEndpoint.parse("localhost").effectivePort, 80)
    }

    func testExplicitSchemeIsNeverOverridden() throws {
        let plain = try HubEndpoint.parse("http://hub.watchwall.example:8791")
        XCTAssertEqual(plain.scheme, "http")
        XCTAssertTrue(plain.isInsecureRemote)
        XCTAssertFalse(plain.usesTLS)
        XCTAssertEqual(plain.webSocketURL.absoluteString, "ws://hub.watchwall.example:8791/ws")

        let secureLoopback = try HubEndpoint.parse("https://localhost:8443")
        XCTAssertEqual(secureLoopback.scheme, "https")
        XCTAssertTrue(secureLoopback.usesTLS)
        XCTAssertFalse(secureLoopback.isInsecureRemote)
    }

    func testBareHostWithoutPortUsesSchemeDefault() throws {
        let remote = try HubEndpoint.parse("192.0.2.10")
        XCTAssertEqual(remote.scheme, "https")
        XCTAssertEqual(remote.effectivePort, 443)
        XCTAssertEqual(remote.keychainAccount, "https://192.0.2.10:443")

        let plain = try HubEndpoint.parse("http://192.0.2.10")
        XCTAssertEqual(plain.effectivePort, 80)
        XCTAssertEqual(plain.keychainAccount, "http://192.0.2.10:80")
    }

    func testTrimsWhitespaceAndTrailingSlashes() throws {
        let endpoint = try HubEndpoint.parse("  http://127.0.0.1:8791//  \n")
        XCTAssertEqual(endpoint, .localhostDefault)
    }

    func testBasePathIsPreserved() throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example:8443/watchwall/")
        XCTAssertEqual(endpoint.basePath, "/watchwall")
        XCTAssertEqual(endpoint.restBaseURL.absoluteString, "https://hub.watchwall.example:8443/watchwall/api/v1")
        XCTAssertEqual(endpoint.webSocketURL.absoluteString, "wss://hub.watchwall.example:8443/watchwall/ws")
        XCTAssertEqual(endpoint.keychainAccount, "https://hub.watchwall.example:8443/watchwall")
    }

    func testKeychainAccountIsolatesReverseProxyBasePaths() throws {
        let alpha = try HubEndpoint.parse("https://hub.watchwall.example:8443/alpha/")
        let beta = try HubEndpoint.parse("https://hub.watchwall.example:8443/beta")
        let root = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        XCTAssertEqual(alpha.keychainAccount, "https://hub.watchwall.example:8443/alpha")
        XCTAssertNotEqual(alpha.keychainAccount, beta.keychainAccount)
        XCTAssertNotEqual(alpha.keychainAccount, root.keychainAccount)
        XCTAssertEqual(
            try HubEndpoint.parse("https://hub.watchwall.example:8443/alpha//").keychainAccount,
            alpha.keychainAccount
        )
        let v6 = try HubEndpoint.parse("http://[::1]:8791/base")
        XCTAssertEqual(v6.keychainAccount, "http://[::1]:8791/base")
        XCTAssertEqual(v6.webSocketURL.absoluteString, "ws://[::1]:8791/base/ws")
    }

    func testKeychainAccountNormalizesHostCase() throws {
        let upper = try HubEndpoint.parse("HTTPS://Hub.WatchWall.Example:8443")
        let lower = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        XCTAssertEqual(upper.keychainAccount, lower.keychainAccount)
        XCTAssertEqual(upper, lower)
    }

    func testInvalidInputIsRejected() {
        XCTAssertThrowsError(try HubEndpoint.parse("")) { XCTAssertEqual($0 as? HubEndpointError, .empty) }
        XCTAssertThrowsError(try HubEndpoint.parse("   ")) { XCTAssertEqual($0 as? HubEndpointError, .empty) }
        XCTAssertThrowsError(try HubEndpoint.parse("http://")) {
            XCTAssertEqual($0 as? HubEndpointError, .missingHost)
        }
        XCTAssertThrowsError(try HubEndpoint.parse("ftp://hub.watchwall.example")) {
            XCTAssertEqual($0 as? HubEndpointError, .unsupportedScheme("ftp"))
        }
        XCTAssertThrowsError(try HubEndpoint.parse("ws://127.0.0.1:8791")) {
            XCTAssertEqual($0 as? HubEndpointError, .unsupportedScheme("ws"))
        }
        XCTAssertThrowsError(try HubEndpoint.parse("http://hub watchwall.example"))
        XCTAssertThrowsError(try HubEndpoint.parse("http://127.0.0.1:99999"))
        XCTAssertThrowsError(try HubEndpoint.parse("http://127.0.0.1:0")) {
            XCTAssertEqual($0 as? HubEndpointError, .invalidPort)
        }
    }

    func testEncodedDelimitersInHostAreRejectedWithoutFallback() {
        let inputs = [
            "http://127.0.0.1%2Fevil.example:8791",
            "https://hub.watchwall.example%23frag",
            "https://hub.watchwall.example%40evil.example",
            "https://hub.watchwall.example%3A8443",
            "https://hub%2Ewatchwall.example",
            "hub.watchwall.example%2Fbase:8443",
            "https://hub.watchwall.example%3Fx=1",
            "https://hub.watchwall.example%5Cbase",
            "https://hub.watchwall.example%20",
            "https://hub.watchwall.example%0A",
        ]
        for input in inputs {
            XCTAssertThrowsError(try HubEndpoint.parse(input), input) {
                XCTAssertEqual($0 as? HubEndpointError, .malformed, input)
            }
        }
    }

    func testNonAsciiAndMalformedBracketedHostsAreRejected() {
        for input in ["https://h\u{00FC}b.watchwall.example", "https://[hub]:8443", "https://[]:8443"] {
            XCTAssertThrowsError(try HubEndpoint.parse(input), input)
        }
    }

    func testDerivedUrlsAlwaysMatchTheParsedHost() throws {
        let inputs = [
            "http://127.0.0.1:8791",
            "https://hub.watchwall.example",
            "https://hub.watchwall.example:8443/a/b",
            "http://[::1]:8791",
            "hub.watchwall.example:8443/base?x=1#frag",
        ]
        for input in inputs {
            let endpoint = try HubEndpoint.parse(input)
            for url in [endpoint.baseURL, endpoint.restBaseURL, endpoint.webSocketURL] {
                let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
                let expectedHost = endpoint.host.contains(":") ? "[\(endpoint.host)]" : endpoint.host
                XCTAssertEqual(components.host, expectedHost, input)
                XCTAssertEqual(components.port, endpoint.port, input)
                XCTAssertNil(components.query, input)
                XCTAssertNil(components.fragment, input)
            }
            XCTAssertTrue(endpoint.restBaseURL.path.hasSuffix("/api/v1"), input)
            XCTAssertTrue(endpoint.webSocketURL.path.hasSuffix("/ws"), input)
        }
    }

    func testCredentialsInUrlAreRejected() {
        XCTAssertThrowsError(try HubEndpoint.parse("http://user:pw@127.0.0.1:8791")) {
            XCTAssertEqual($0 as? HubEndpointError, .credentialsNotAllowed)
        }
    }

    func testCodableRoundTripsAsString() throws {
        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        let data = try JSONEncoder().encode(endpoint)
        XCTAssertEqual(String(data: data, encoding: .utf8), "\"https:\\/\\/hub.watchwall.example:8443\"")
        XCTAssertEqual(try JSONDecoder().decode(HubEndpoint.self, from: data), endpoint)
        XCTAssertThrowsError(try JSONDecoder().decode(HubEndpoint.self, from: Data("\"ftp://x\"".utf8)))
    }
}

final class HubEndpointSettingsStoreTests: XCTestCase {
    private func makeSuiteName() -> String {
        "com.watchwall.tests.\(UUID().uuidString)"
    }

    func testSaveAndLoadLastEndpoint() throws {
        let suite = makeSuiteName()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = HubEndpointSettingsStore(suiteName: suite)
        XCTAssertNil(store.loadLastEndpoint())
        XCTAssertNil(store.loadLastEndpointString())

        let endpoint = try HubEndpoint.parse("https://hub.watchwall.example:8443")
        store.save(endpoint)
        XCTAssertEqual(store.loadLastEndpoint(), endpoint)
        XCTAssertEqual(store.loadLastEndpointString(), "https://hub.watchwall.example:8443")

        store.clear()
        XCTAssertNil(store.loadLastEndpoint())
    }

    func testOnlyTheUrlStringIsPersisted() throws {
        let suite = makeSuiteName()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store = HubEndpointSettingsStore(suiteName: suite)
        store.save(.localhostDefault)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let persisted = defaults.persistentDomain(forName: suite) ?? [:]
        XCTAssertEqual(persisted.keys.sorted(), [HubEndpointSettingsStore.defaultKey])
        XCTAssertEqual(persisted[HubEndpointSettingsStore.defaultKey] as? String, "http://127.0.0.1:8791")
    }

    func testUnparseableStoredValueYieldsNil() throws {
        let suite = makeSuiteName()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("ftp://hub.watchwall.example", forKey: HubEndpointSettingsStore.defaultKey)
        let store = HubEndpointSettingsStore(suiteName: suite)
        XCTAssertNil(store.loadLastEndpoint())
        XCTAssertEqual(store.loadLastEndpointString(), "ftp://hub.watchwall.example")
    }
}
