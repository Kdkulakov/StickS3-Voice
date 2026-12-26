import Foundation
import Security

enum CredentialAccount: String, Codable, CaseIterable, Sendable {
    case pairing = "usb-host"
    case openAI = "openai-mac"
    case todoist = "todoist-mac"
    case gateway = "server-profile"
    case diarynchy = "diarynchy-webhook"
}

struct SavedCredentials: Codable, Sendable {
    private var values: [String: String] = [:]
    var pending: Set<CredentialAccount> = []

    subscript(_ account: CredentialAccount) -> String? {
        get { values[account.rawValue] }
        set { values[account.rawValue] = newValue }
    }
}

actor Secrets {
    static let shared = Secrets(
        read: { try LoginKeychain.read($0, $1) },
        write: { try LoginKeychain.write($0, $1, $2) }
    )
    static let account = "credentials-v1"

    private let read: @Sendable (String, Bool) throws -> Data?
    private let write: @Sendable (String, Data, Bool) throws -> Void
    private(set) var existingInstallation = false
    private var current: SavedCredentials?

    init(read: @Sendable @escaping (String, Bool) throws -> Data?,
         write: @Sendable @escaping (String, Data, Bool) throws -> Void) {
        self.read = read
        self.write = write
    }

    func load() throws -> SavedCredentials {
        if let current { return current }
        if let stored = try read(Self.account, true) {
            let saved = try JSONDecoder().decode(SavedCredentials.self, from: stored)
            guard saved[.pairing] != nil else { throw StickError.keychain(errSecDecode) }
            existingInstallation = true
            current = saved
            return saved
        }

        var saved = SavedCredentials()
        let legacy = try legacyValue(.pairing, interactive: true)
        existingInstallation = legacy != nil
        saved[.pairing] = try legacy ?? Self.makePairingToken()
        // Import everything macOS already permits. Keep inaccessible entries for explicit recovery.
        for account in CredentialAccount.allCases where account != .pairing && account != .diarynchy {
            do { saved[account] = try legacyValue(account, interactive: false) }
            catch { saved.pending.insert(account) }
        }
        try persist(saved, create: true)
        return saved
    }

    func restore(_ account: CredentialAccount) throws -> String? {
        var saved = try load()
        guard saved.pending.contains(account) else { return saved[account] }
        let value = try legacyValue(account, interactive: true)
        saved[account] = value
        saved.pending.remove(account)
        try persist(saved)
        return value
    }

    func set(_ account: CredentialAccount, _ value: String) throws {
        var saved = try load()
        guard saved[account] != value || saved.pending.contains(account) else { return }
        saved[account] = value
        saved.pending.remove(account)
        try persist(saved)
    }

    private func legacyValue(_ account: CredentialAccount, interactive: Bool) throws -> String? {
        guard let data = try read(account.rawValue, interactive) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else { throw StickError.keychain(errSecDecode) }
        return value
    }

    private func persist(_ saved: SavedCredentials, create: Bool = false) throws {
        try write(Self.account, JSONEncoder().encode(saved), create)
        current = saved
    }

    private static func makePairingToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw StickError.keychain(status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

private enum LoginKeychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.sticks3.voice", kSecAttrAccount as String: account]
    }

    static func read(_ account: String, _ interactive: Bool) throws -> Data? {
        if interactive { return try readItem(account) }
        return try withoutPrompts { try readItem(account) }
    }

    // These Security APIs control prompts for the file-based login keychain.
    private static func withoutPrompts<T>(_ action: () throws -> T) throws -> T {
        var allowed: DarwinBoolean = false
        let previousStatus = SecKeychainGetUserInteractionAllowed(&allowed)
        guard previousStatus == errSecSuccess else { throw StickError.keychain(previousStatus) }
        let status = SecKeychainSetUserInteractionAllowed(false)
        guard status == errSecSuccess else { throw StickError.keychain(status) }
        defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
        return try action()
    }

    private static func readItem(_ account: String) throws -> Data? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw StickError.keychain(status) }
        guard let data = result as? Data else { throw StickError.keychain(errSecDecode) }
        return data
    }

    static func write(_ account: String, _ data: Data, _ create: Bool) throws {
        var query = query(account)
        let dataKey = kSecValueData as String
        if create {
            query[dataKey] = data
            let status = SecItemAdd(query as CFDictionary, nil)
            guard status == errSecSuccess else { throw StickError.keychain(status) }
        } else {
            let status = SecItemUpdate(query as CFDictionary, [dataKey: data] as CFDictionary)
            guard status == errSecSuccess else { throw StickError.keychain(status) }
        }
    }
}
