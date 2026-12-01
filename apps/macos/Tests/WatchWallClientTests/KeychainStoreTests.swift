import Foundation
import Security
import XCTest
import os
@testable import WatchWallClient

/// Simulates the Security framework in memory so none of these tests touch the live login Keychain.
private final class FakeKeychainBackend: Sendable {
    enum Operation: Sendable, Equatable {
        case copyMatching, add, update, delete
    }

    private struct State: @unchecked Sendable {
        var items: [String: Data] = [:]
        var operations: [Operation] = []
        var copyQueries: [[String: Any]] = []
        var addQueries: [[String: Any]] = []
        var updateQueries: [[String: Any]] = []
        var updateAttributes: [[String: Any]] = []
        var deleteQueries: [[String: Any]] = []
        var forcedStatus: OSStatus?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var operations: [Operation] { state.withLockUnchecked { $0.operations } }
    var copyQueries: [[String: Any]] { state.withLockUnchecked { $0.copyQueries } }
    var addQueries: [[String: Any]] { state.withLockUnchecked { $0.addQueries } }
    var updateQueries: [[String: Any]] { state.withLockUnchecked { $0.updateQueries } }
    var deleteQueries: [[String: Any]] { state.withLockUnchecked { $0.deleteQueries } }
    var updateAttributes: [[String: Any]] { state.withLockUnchecked { $0.updateAttributes } }

    func force(status: OSStatus?) { state.withLockUnchecked { $0.forcedStatus = status } }
    func plant(_ data: Data, account: String) { state.withLockUnchecked { $0.items[account] = data } }

    private static func account(in query: [String: Any]) -> String {
        (query[kSecAttrAccount as String] as? String) ?? ""
    }

    var backend: KeychainBackend {
        KeychainBackend(
            copyMatching: { query in
                self.state.withLockUnchecked { state in
                    state.operations.append(.copyMatching)
                    state.copyQueries.append(query)
                    if let forced = state.forcedStatus { return (forced, nil) }
                    if let data = state.items[Self.account(in: query)] { return (errSecSuccess, data) }
                    return (errSecItemNotFound, nil)
                }
            },
            add: { query in
                self.state.withLockUnchecked { state in
                    state.operations.append(.add)
                    state.addQueries.append(query)
                    if let forced = state.forcedStatus { return forced }
                    let account = Self.account(in: query)
                    if state.items[account] != nil { return errSecDuplicateItem }
                    state.items[account] = query[kSecValueData as String] as? Data
                    return errSecSuccess
                }
            },
            update: { query, attributes in
                self.state.withLockUnchecked { state in
                    state.operations.append(.update)
                    state.updateQueries.append(query)
                    state.updateAttributes.append(attributes)
                    if let forced = state.forcedStatus { return forced }
                    let account = Self.account(in: query)
                    guard state.items[account] != nil else { return errSecItemNotFound }
                    state.items[account] = attributes[kSecValueData as String] as? Data
                    return errSecSuccess
                }
            },
            delete: { query in
                self.state.withLockUnchecked { state in
                    state.operations.append(.delete)
                    state.deleteQueries.append(query)
                    if let forced = state.forcedStatus { return forced }
                    let account = Self.account(in: query)
                    guard state.items.removeValue(forKey: account) != nil else { return errSecItemNotFound }
                    return errSecSuccess
                }
            }
        )
    }
}

final class InMemoryTokenStoreTests: XCTestCase {
    private let account = "http://127.0.0.1:8791"
    private let token = "example-token-do-not-use"

    func testLoadMissingReturnsNil() throws {
        XCTAssertNil(try InMemoryTokenStore().loadToken(for: account))
    }

    func testSaveThenLoad() throws {
        let store = InMemoryTokenStore()
        try store.saveToken(token, for: account)
        XCTAssertEqual(try store.loadToken(for: account), token)
    }

    func testSaveOverwrites() throws {
        let store = InMemoryTokenStore()
        try store.saveToken("example-token-one", for: account)
        try store.saveToken("example-token-two", for: account)
        XCTAssertEqual(try store.loadToken(for: account), "example-token-two")
    }

    func testDeleteRemovesAndIsIdempotent() throws {
        let store = InMemoryTokenStore()
        try store.saveToken(token, for: account)
        try store.deleteToken(for: account)
        XCTAssertNil(try store.loadToken(for: account))
        XCTAssertNoThrow(try store.deleteToken(for: account))
    }

    func testAccountsAreIsolated() throws {
        let store = InMemoryTokenStore()
        try store.saveToken("example-token-a", for: "http://127.0.0.1:8791")
        try store.saveToken("example-token-b", for: "https://hub.watchwall.example:443")
        XCTAssertEqual(try store.loadToken(for: "http://127.0.0.1:8791"), "example-token-a")
        XCTAssertEqual(try store.loadToken(for: "https://hub.watchwall.example:443"), "example-token-b")
    }

    func testEmptyAndWhitespaceAccountsAreRejected() {
        let store = InMemoryTokenStore()
        for bad in ["", "   ", "\n\t"] {
            XCTAssertThrowsError(try store.saveToken(token, for: bad)) {
                XCTAssertEqual($0 as? KeychainError, .emptyAccount)
            }
            XCTAssertThrowsError(try store.loadToken(for: bad)) {
                XCTAssertEqual($0 as? KeychainError, .emptyAccount)
            }
            XCTAssertThrowsError(try store.deleteToken(for: bad)) {
                XCTAssertEqual($0 as? KeychainError, .emptyAccount)
            }
        }
    }

    func testInitialTokens() throws {
        let store = InMemoryTokenStore(tokens: [account: token])
        XCTAssertEqual(try store.loadToken(for: account), token)
    }
}

final class KeychainQueryTests: XCTestCase {
    private let service = KeychainTokenStore.defaultService
    private let account = "https://hub.watchwall.example:8443"
    private let token = "example-token-do-not-use"

    func testDefaultService() {
        XCTAssertEqual(KeychainTokenStore.defaultService, "com.watchwall.hub.auth")
        XCTAssertEqual(KeychainTokenStore().service, "com.watchwall.hub.auth")
    }

    func testBaseQueryAttributes() {
        let query = KeychainTokenStore.makeQueryDictionary(service: service, account: account)
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecAttrService as String] as? String, service)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(query.count, 3)
    }

    func testLoadQueryRequestsSingleDataResult() {
        let query = KeychainTokenStore.makeLoadQuery(service: service, account: account)
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertNil(query[kSecValueData as String])
    }

    func testDefaultProtectionModeIsLoginKeychain() {
        XCTAssertEqual(KeychainTokenStore().protectionMode, .loginKeychain)
        XCTAssertEqual(KeychainTokenStore(service: "com.watchwall.tests.synthetic").protectionMode, .loginKeychain)
        XCTAssertEqual(KeychainTokenStore(protectionMode: .dataProtection).protectionMode, .dataProtection)
    }

    // Login Keychain: unbundled `swift run` builds must not hit errSecMissingEntitlement (-34018), and
    // kSecAttrAccessible is unsupported on the file-based Keychain (TN3137).
    func testLoginKeychainQueriesOmitDataProtectionAndAccessibility() {
        let queries = [
            KeychainTokenStore.makeQueryDictionary(service: service, account: account),
            KeychainTokenStore.makeLoadQuery(service: service, account: account),
            KeychainTokenStore.makeDeleteQuery(service: service, account: account),
            KeychainTokenStore.makeAddQuery(service: service, account: account, token: token),
            KeychainTokenStore.makeQueryDictionary(service: service, account: account, protectionMode: .loginKeychain),
            KeychainTokenStore.makeAddQuery(
                service: service, account: account, token: token, protectionMode: .loginKeychain
            ),
        ]
        for query in queries {
            XCTAssertNil(query[kSecAttrAccessible as String])
            XCTAssertNil(query[kSecUseDataProtectionKeychain as String])
            XCTAssertEqual(query[kSecAttrService as String] as? String, service)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, account)
        }
        let attributes = KeychainTokenStore.makeUpdateAttributes(token: token, protectionMode: .loginKeychain)
        XCTAssertNil(attributes[kSecAttrAccessible as String])
        XCTAssertNil(attributes[kSecUseDataProtectionKeychain as String])
    }

    func testAddQueryCarriesTokenAndLabel() {
        for mode in [KeychainProtectionMode.loginKeychain, .dataProtection] {
            let query = KeychainTokenStore.makeAddQuery(
                service: service, account: account, token: token, protectionMode: mode
            )
            XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(query[kSecAttrService as String] as? String, service)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, account)
            XCTAssertEqual(query[kSecValueData as String] as? Data, Data(token.utf8))
            XCTAssertEqual(query[kSecAttrLabel as String] as? String, "WatchWall Hub Token")
        }
    }

    func testDataProtectionQueriesSelectTheDataProtectionKeychain() {
        let queries = [
            KeychainTokenStore.makeQueryDictionary(service: service, account: account, protectionMode: .dataProtection),
            KeychainTokenStore.makeLoadQuery(service: service, account: account, protectionMode: .dataProtection),
            KeychainTokenStore.makeDeleteQuery(service: service, account: account, protectionMode: .dataProtection),
            KeychainTokenStore.makeAddQuery(
                service: service, account: account, token: token, protectionMode: .dataProtection
            ),
        ]
        for query in queries {
            XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        }
        // Accessibility is a stored attribute: only add / update carry it, never match queries.
        XCTAssertNil(queries[0][kSecAttrAccessible as String])
        XCTAssertNil(queries[1][kSecAttrAccessible as String])
        XCTAssertNil(queries[2][kSecAttrAccessible as String])
        XCTAssertEqual(
            queries[3][kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
    }

    func testUpdateAttributes() {
        let attributes = KeychainTokenStore.makeUpdateAttributes(token: token)
        XCTAssertEqual(attributes[kSecValueData as String] as? Data, Data(token.utf8))
        XCTAssertEqual(attributes[kSecAttrLabel as String] as? String, "WatchWall Hub Token")
        // Identity attributes belong in the query, never in the update dictionary.
        XCTAssertNil(attributes[kSecClass as String])
        XCTAssertNil(attributes[kSecAttrAccount as String])
        XCTAssertNil(attributes[kSecUseDataProtectionKeychain as String])
    }

    func testDataProtectionUpdateAttributesCarryAccessibility() {
        let attributes = KeychainTokenStore.makeUpdateAttributes(token: token, protectionMode: .dataProtection)
        XCTAssertEqual(attributes[kSecValueData as String] as? Data, Data(token.utf8))
        XCTAssertEqual(
            attributes[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        XCTAssertNil(attributes[kSecClass as String])
        XCTAssertNil(attributes[kSecAttrAccount as String])
        XCTAssertNil(attributes[kSecUseDataProtectionKeychain as String])
    }

    func testDeleteQueryMatchesIdentityOnly() {
        let query = KeychainTokenStore.makeDeleteQuery(service: service, account: account)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, account)
        XCTAssertNil(query[kSecValueData as String])
        XCTAssertNil(query[kSecReturnData as String])
    }
}

final class KeychainTokenStoreBehaviorTests: XCTestCase {
    private let account = "http://192.0.2.10:8791"
    private let token = "example-token-do-not-use"

    private func makeStore(
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> (KeychainTokenStore, FakeKeychainBackend) {
        let fake = FakeKeychainBackend()
        let store = KeychainTokenStore(
            service: "com.watchwall.tests.synthetic", protectionMode: protectionMode, backend: fake.backend
        )
        return (store, fake)
    }

    func testLoginKeychainModeNeverSendsDataProtectionOrAccessibility() throws {
        let (store, fake) = makeStore()
        XCTAssertEqual(store.protectionMode, .loginKeychain)
        try store.saveToken("example-token-one", for: account)
        try store.saveToken("example-token-two", for: account) // add -> duplicate -> update
        _ = try store.loadToken(for: account)
        try store.deleteToken(for: account)

        XCTAssertEqual(fake.operations, [.add, .add, .update, .copyMatching, .delete])
        let allQueries = fake.addQueries + fake.updateQueries + fake.copyQueries + fake.deleteQueries
            + fake.updateAttributes
        XCTAssertEqual(allQueries.count, 6)
        for query in allQueries {
            XCTAssertNil(query[kSecUseDataProtectionKeychain as String])
            XCTAssertNil(query[kSecAttrAccessible as String])
        }
    }

    func testDataProtectionModePlumbsThroughEveryOperation() throws {
        let (store, fake) = makeStore(protectionMode: .dataProtection)
        try store.saveToken("example-token-one", for: account)
        try store.saveToken("example-token-two", for: account) // add -> duplicate -> update
        _ = try store.loadToken(for: account)
        try store.deleteToken(for: account)

        XCTAssertEqual(fake.operations, [.add, .add, .update, .copyMatching, .delete])
        // Every query that selects an item (add, update's match query, load, delete) targets the data protection
        // Keychain, including the update issued from the duplicate-item path.
        for query in fake.addQueries + fake.updateQueries + fake.copyQueries + fake.deleteQueries {
            XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
        }
        // Accessibility is set on add and update attributes only.
        let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        for query in fake.addQueries {
            XCTAssertEqual(query[kSecAttrAccessible as String] as? String, accessible)
        }
        for attributes in fake.updateAttributes {
            XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, accessible)
            XCTAssertNil(attributes[kSecUseDataProtectionKeychain as String])
        }
        for query in fake.updateQueries + fake.copyQueries + fake.deleteQueries {
            XCTAssertNil(query[kSecAttrAccessible as String])
        }
    }

    func testSaveAddsThenLoads() throws {
        let (store, fake) = makeStore()
        try store.saveToken(token, for: account)
        XCTAssertEqual(try store.loadToken(for: account), token)
        XCTAssertEqual(fake.operations, [.add, .copyMatching])
        XCTAssertEqual(
            fake.addQueries.first?[kSecAttrService as String] as? String,
            "com.watchwall.tests.synthetic"
        )
    }

    func testDuplicateItemFallsBackToUpdate() throws {
        let (store, fake) = makeStore()
        try store.saveToken("example-token-one", for: account)
        try store.saveToken("example-token-two", for: account)
        XCTAssertEqual(fake.operations, [.add, .add, .update])
        XCTAssertEqual(
            fake.updateAttributes.first?[kSecValueData as String] as? Data,
            Data("example-token-two".utf8)
        )
        XCTAssertEqual(try store.loadToken(for: account), "example-token-two")
    }

    func testLoadMissingItemReturnsNil() throws {
        let (store, _) = makeStore()
        XCTAssertNil(try store.loadToken(for: account))
    }

    func testDeleteMissingItemIsNoOp() throws {
        let (store, fake) = makeStore()
        XCTAssertNoThrow(try store.deleteToken(for: account))
        XCTAssertEqual(fake.operations, [.delete])
    }

    func testDeleteRemovesStoredItem() throws {
        let (store, _) = makeStore()
        try store.saveToken(token, for: account)
        try store.deleteToken(for: account)
        XCTAssertNil(try store.loadToken(for: account))
    }

    func testUnexpectedStatusIsMapped() {
        let (store, fake) = makeStore()
        fake.force(status: errSecAuthFailed)
        XCTAssertThrowsError(try store.loadToken(for: account)) {
            XCTAssertEqual($0 as? KeychainError, .unexpectedStatus(errSecAuthFailed))
        }
        XCTAssertThrowsError(try store.saveToken(token, for: account)) {
            XCTAssertEqual($0 as? KeychainError, .unexpectedStatus(errSecAuthFailed))
        }
        XCTAssertThrowsError(try store.deleteToken(for: account)) {
            XCTAssertEqual($0 as? KeychainError, .unexpectedStatus(errSecAuthFailed))
        }
    }

    func testNonUtf8DataIsInvalidTokenData() {
        let (store, fake) = makeStore()
        fake.plant(Data([0xFF, 0xFE, 0xFD]), account: account)
        XCTAssertThrowsError(try store.loadToken(for: account)) {
            XCTAssertEqual($0 as? KeychainError, .invalidTokenData)
        }
    }

    func testEmptyAccountNeverReachesBackend() {
        let (store, fake) = makeStore()
        XCTAssertThrowsError(try store.saveToken(token, for: "  ")) {
            XCTAssertEqual($0 as? KeychainError, .emptyAccount)
        }
        XCTAssertThrowsError(try store.loadToken(for: "")) {
            XCTAssertEqual($0 as? KeychainError, .emptyAccount)
        }
        XCTAssertThrowsError(try store.deleteToken(for: "\n")) {
            XCTAssertEqual($0 as? KeychainError, .emptyAccount)
        }
        XCTAssertTrue(fake.operations.isEmpty)
    }

    func testErrorDescriptionsNeverEchoTokens() {
        let descriptions = [
            KeychainError.unexpectedStatus(errSecAuthFailed),
            .invalidTokenData,
            .emptyAccount,
        ].compactMap(\.errorDescription)
        XCTAssertEqual(descriptions.count, 3)
        XCTAssertTrue(descriptions.allSatisfy { !$0.contains(token) })
    }
}
