import Foundation
import Security
import os

// MARK: - Token store abstraction

/// Persistence for hub bearer tokens, keyed by an opaque account string
/// (see ``HubEndpoint/keychainAccount``).
///
/// Implementations MUST NOT log token values.
public protocol TokenStore: Sendable {
    func loadToken(for account: String) throws -> String?
    func saveToken(_ token: String, for account: String) throws
    func deleteToken(for account: String) throws
}

public enum KeychainError: Error, Sendable, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidTokenData
    case emptyAccount
}

extension KeychainError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .unexpectedStatus(status):
            let message = SecCopyErrorMessageString(status, nil) as String?
            return "Keychain operation failed (\(status))" + (message.map { ": \($0)" } ?? "")
        case .invalidTokenData:
            return "The stored token could not be decoded."
        case .emptyAccount:
            return "A non-empty account name is required."
        }
    }
}

/// Trims an account name and rejects empty / whitespace-only values.
private func validatedTokenAccount(_ account: String) throws -> String {
    let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw KeychainError.emptyAccount }
    return trimmed
}

// MARK: - Security framework seam

/// Thin seam over the `SecItem*` C API so the upsert / not-found / error-mapping logic can be unit tested
/// without touching the live login Keychain.
struct KeychainBackend: Sendable {
    var copyMatching: @Sendable ([String: Any]) -> (status: OSStatus, data: Data?)
    var add: @Sendable ([String: Any]) -> OSStatus
    var update: @Sendable (_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    var delete: @Sendable ([String: Any]) -> OSStatus

    static let live = KeychainBackend(
        copyMatching: { query in
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result as? Data)
        },
        add: { query in
            SecItemAdd(query as CFDictionary, nil)
        },
        update: { query, attributes in
            SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        },
        delete: { query in
            SecItemDelete(query as CFDictionary)
        }
    )
}

// MARK: - Keychain-backed store

/// Which macOS Keychain implementation ``KeychainTokenStore`` talks to.
public enum KeychainProtectionMode: Sendable, Equatable {
    /// The file-based login Keychain. Works for unbundled / unsigned executables such as `swift run WatchWallApp`
    /// (the data protection Keychain fails there with `errSecMissingEntitlement`, -34018).
    /// `kSecAttrAccessible` is unsupported on this Keychain (Apple TN3137), so it is never set.
    case loginKeychain
    /// The data protection Keychain (`kSecUseDataProtectionKeychain`) with
    /// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Requires an entitled, signed `.app` build.
    case dataProtection
}

/// Stores bearer tokens as generic-password items in the macOS Keychain.
public final class KeychainTokenStore: TokenStore, Sendable {
    public static let defaultService = "com.watchwall.hub.auth"
    /// Human-readable label shown in Keychain Access.
    public static let itemLabel = "WatchWall Hub Token"

    public let service: String
    public let protectionMode: KeychainProtectionMode
    private let backend: KeychainBackend

    public init(
        service: String = KeychainTokenStore.defaultService,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) {
        self.service = service
        self.protectionMode = protectionMode
        self.backend = .live
    }

    init(
        service: String = KeychainTokenStore.defaultService,
        protectionMode: KeychainProtectionMode = .loginKeychain,
        backend: KeychainBackend
    ) {
        self.service = service
        self.protectionMode = protectionMode
        self.backend = backend
    }

    // MARK: Pure query builders (unit-tested without touching the Keychain)

    /// Identity attributes shared by every operation: class, service, account (plus the data protection
    /// Keychain selector when that mode is active).
    public static func makeQueryDictionary(
        service: String,
        account: String,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if protectionMode == .dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public static func makeLoadQuery(
        service: String,
        account: String,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> [String: Any] {
        var query = makeQueryDictionary(service: service, account: account, protectionMode: protectionMode)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    public static func makeAddQuery(
        service: String,
        account: String,
        token: String,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> [String: Any] {
        var query = makeQueryDictionary(service: service, account: account, protectionMode: protectionMode)
        for (key, value) in makeUpdateAttributes(token: token, protectionMode: protectionMode) {
            query[key] = value
        }
        return query
    }

    /// Mutable attributes only: the secret, the label, and (data protection mode only) accessibility.
    public static func makeUpdateAttributes(
        token: String,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrLabel as String: itemLabel,
        ]
        if protectionMode == .dataProtection {
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return attributes
    }

    public static func makeDeleteQuery(
        service: String,
        account: String,
        protectionMode: KeychainProtectionMode = .loginKeychain
    ) -> [String: Any] {
        makeQueryDictionary(service: service, account: account, protectionMode: protectionMode)
    }

    // MARK: TokenStore

    public func loadToken(for account: String) throws -> String? {
        let account = try validatedTokenAccount(account)
        let result = backend.copyMatching(Self.makeLoadQuery(service: service, account: account, protectionMode: protectionMode))
        switch result.status {
        case errSecSuccess:
            guard let data = result.data, let token = String(data: data, encoding: .utf8) else {
                throw KeychainError.invalidTokenData
            }
            return token
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(result.status)
        }
    }

    public func saveToken(_ token: String, for account: String) throws {
        let account = try validatedTokenAccount(account)
        let addStatus = backend.add(
            Self.makeAddQuery(service: service, account: account, token: token, protectionMode: protectionMode)
        )
        switch addStatus {
        case errSecSuccess:
            return
        case errSecDuplicateItem:
            let updateStatus = backend.update(
                Self.makeQueryDictionary(service: service, account: account, protectionMode: protectionMode),
                Self.makeUpdateAttributes(token: token, protectionMode: protectionMode)
            )
            guard updateStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(updateStatus)
            }
        default:
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    public func deleteToken(for account: String) throws {
        let account = try validatedTokenAccount(account)
        let status = backend.delete(Self.makeDeleteQuery(service: service, account: account, protectionMode: protectionMode))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

// MARK: - In-memory store

/// Deterministic, process-local token store for tests and mock mode. Never persists anything.
public final class InMemoryTokenStore: TokenStore, Sendable {
    private let tokens: OSAllocatedUnfairLock<[String: String]>

    public init(tokens: [String: String] = [:]) {
        self.tokens = OSAllocatedUnfairLock(initialState: tokens)
    }

    public func loadToken(for account: String) throws -> String? {
        let account = try validatedTokenAccount(account)
        return tokens.withLock { $0[account] }
    }

    public func saveToken(_ token: String, for account: String) throws {
        let account = try validatedTokenAccount(account)
        tokens.withLock { $0[account] = token }
    }

    public func deleteToken(for account: String) throws {
        let account = try validatedTokenAccount(account)
        tokens.withLock { _ = $0.removeValue(forKey: account) }
    }
}
