import CryptoKit
import Foundation
import LocalAuthentication
import Security

nonisolated enum RemoteControlTokenStoreError: Error, Equatable, Sendable {
    case keychainUnavailable(OSStatus)
    case randomGenerationFailed(OSStatus)
}

nonisolated protocol RemoteControlTokenStore: Sendable {
    func readToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String?
    func ensureToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String
    func rotateToken() throws(RemoteControlTokenStoreError) -> String
    func deleteToken() throws(RemoteControlTokenStoreError)
}

nonisolated enum RemoteControlTokenGenerator {
    static func generateToken() throws(RemoteControlTokenStoreError) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw .randomGenerationFailed(status)
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

nonisolated enum RemoteControlTokenVerifier {
    static func sha256(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= (x ^ y)
        }
        return diff == 0
    }

    static func matches(candidate: String, expectedDigest: Data) -> Bool {
        constantTimeEquals(sha256(candidate), expectedDigest)
    }
}

/// Targets the Legacy File-Based Keychain (`kSecClassGenericPassword`, without
/// `kSecUseDataProtectionKeychain`) so unsigned/ad-hoc and Developer ID builds
/// store the API token consistently.
nonisolated final class KeychainRemoteControlTokenStore: RemoteControlTokenStore, @unchecked Sendable {
    static let defaultService = "com.suku.eucaly.remote-control"
    static let defaultAccount = "api-token"

    private let service: String
    private let account: String

    init(service: String = defaultService, account: String = defaultAccount) {
        self.service = service
        self.account = account
    }

    func readToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String? {
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction

        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecUseAuthenticationContext: context,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw .keychainUnavailable(status)
        }
        guard let data = result as? Data, let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            return nil
        }
        return token
    }

    func ensureToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String {
        if let existing = try readToken(allowInteraction: allowInteraction) {
            return existing
        }
        let generated = try RemoteControlTokenGenerator.generateToken()
        try saveToken(generated, allowInteraction: allowInteraction)
        return generated
    }

    func rotateToken() throws(RemoteControlTokenStoreError) -> String {
        let generated = try RemoteControlTokenGenerator.generateToken()
        try saveToken(generated, allowInteraction: true)
        return generated
    }

    func deleteToken() throws(RemoteControlTokenStoreError) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw .keychainUnavailable(status)
        }
    }

    private func saveToken(_ token: String, allowInteraction: Bool) throws(RemoteControlTokenStoreError) {
        let data = Data(token.utf8)
        let context = LAContext()
        context.interactionNotAllowed = !allowInteraction

        let matchQuery: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecUseAuthenticationContext: context,
        ]
        let updateFields: [CFString: Any] = [
            kSecValueData: data,
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateFields as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw .keychainUnavailable(updateStatus)
        }

        var addQuery = matchQuery
        addQuery[kSecValueData] = data
        addQuery[kSecAttrLabel] = "eucaly Remote Control API Token"
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw .keychainUnavailable(addStatus)
        }
    }
}

nonisolated final class InMemoryRemoteControlTokenStore: RemoteControlTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    private var simulatedError: OSStatus?

    init(initialToken: String? = nil, simulatedError: OSStatus? = nil) {
        self.token = initialToken
        self.simulatedError = simulatedError
    }

    func setSimulatedError(_ status: OSStatus?) {
        lock.lock()
        simulatedError = status
        lock.unlock()
    }

    func readToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let err = simulatedError { throw .keychainUnavailable(err) }
        return token
    }

    func ensureToken(allowInteraction: Bool) throws(RemoteControlTokenStoreError) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let err = simulatedError { throw .keychainUnavailable(err) }
        if let existing = token { return existing }
        let generated = try RemoteControlTokenGenerator.generateToken()
        token = generated
        return generated
    }

    func rotateToken() throws(RemoteControlTokenStoreError) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let err = simulatedError { throw .keychainUnavailable(err) }
        let generated = try RemoteControlTokenGenerator.generateToken()
        token = generated
        return generated
    }

    func deleteToken() throws(RemoteControlTokenStoreError) {
        lock.lock()
        defer { lock.unlock() }
        if let err = simulatedError { throw .keychainUnavailable(err) }
        token = nil
    }
}
