import WalletDomain
import WalletStorageSupport
// ∅ 2026 lil org

import Foundation

struct Keychain: Sendable {

    typealias CopyMatching = @Sendable (
        CFDictionary,
        UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus
    typealias Add = @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    typealias Update = @Sendable (CFDictionary, CFDictionary) -> OSStatus
    typealias Delete = @Sendable (CFDictionary) -> OSStatus

    private let copyMatching: CopyMatching
    private let add: Add
    private let update: Update
    private let delete: Delete

    init(
        copyMatching: @escaping CopyMatching = SecItemCopyMatching,
        add: @escaping Add = SecItemAdd,
        update: @escaping Update = SecItemUpdate,
        delete: @escaping Delete = SecItemDelete
    ) {
        self.copyMatching = copyMatching
        self.add = add
        self.update = update
        self.delete = delete
    }

    private let accessGroup = "8DXC3N7E7P.org.lil.keychain"

    private enum ItemKey {
        case password
        case wallet(id: String)
        case raw(key: String)

        private static let commonPrefix = "org.lil.wallet."
        private static let walletPrefix = "wallet."
        private static let fullWalletPrefix = commonPrefix + walletPrefix
        private static let fullWalletPrefixCount = fullWalletPrefix.count

        var stringValue: String {
            switch self {
            case .password:
                return ItemKey.commonPrefix + "password"
            case let .wallet(id: id):
                return ItemKey.commonPrefix + ItemKey.walletPrefix + id
            case let .raw(key: key):
                return key
            }
        }

        static func walletId(key: String) -> String? {
            guard key.hasPrefix(fullWalletPrefix) else { return nil }
            return String(key.dropFirst(fullWalletPrefixCount))
        }

    }

    func readPasswordSecret() throws -> SecretBytes? {
        guard var data = try read(key: .password) else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        return try data.withUnsafeBytes { bytes in
            guard let range = SecretUTF8.decodedRange(in: bytes), !range.isEmpty else {
                throw WalletCredentialError.invalidPasswordData
            }
            return SecretBytes(copying: UnsafeRawBufferPointer(rebasing: bytes[range]))
        }
    }

    func passwordState() throws -> WalletPasswordState {
        if let password = try readPasswordSecret() {
            password.invalidate()
            return .present
        }
        guard try readAllWalletIDs().isEmpty else { throw WalletCredentialError.orphanedWallets }
        return .missing
    }

    func createPasswordIfMissing(
        _ password: String,
        beforeInsert: () throws -> Void
    ) throws -> WalletPasswordCreationResult {
        try Task.checkCancellation()
        guard password.isOkAsPassword else { throw WalletCredentialError.invalidPasswordData }
        guard try passwordState() == .missing else { return .alreadyExists }
        try Task.checkCancellation()
        try beforeInsert()
        try Task.checkCancellation()
        // The reader consumes one UTF-8 BOM, so keep a leading U+FEFF in the password payload.
        let marker: [UInt8] = password.hasPrefix("\u{feff}") ? [0xef, 0xbb, 0xbf] : []
        let secret = SecretBytes(count: marker.count + password.utf8.count) { bytes in
            for (index, byte) in marker.enumerated() { bytes[index] = byte }
            for (index, byte) in password.utf8.enumerated() { bytes[marker.count + index] = byte }
        }
        defer { secret.invalidate() }
        let status = try secret.withTemporaryData { add(saveQuery(data: $0, key: .password) as CFDictionary, nil) }
        switch status {
        case errSecSuccess: return .created
        case errSecDuplicateItem: return .alreadyExists
        default: throw WalletCredentialError.failedToSave(status)
        }
    }

    func readAllWalletIDs() throws -> [String] {
        let items = try allStoredItemAttributes()
        let missingCreationDate = Date.distantFuture
        let wallets = items.compactMap { item -> (id: String, createdAt: Date)? in
            guard let key = item[kSecAttrAccount as String] as? String,
                  let id = ItemKey.walletId(key: key) else { return nil }
            return (
                id: id,
                createdAt: item[kSecAttrCreationDate as String] as? Date ?? missingCreationDate
            )
        }
        return wallets.sorted { left, right in
            if left.createdAt != right.createdAt {
                return left.createdAt < right.createdAt
            }
            return left.id < right.id
        }.map(\.id)
    }

    func readWalletRecord(id: String) throws -> Data {
        do {
            guard let data = try read(key: .wallet(id: id)) else { throw WalletRecordChange.missing }
            return data
        } catch WalletCredentialError.failedToRead(errSecDecode) {
            throw WalletRecordChange.corrupt
        }
    }

    func readWalletData(id: String) throws -> Data? {
        do { return try readWalletRecord(id: id) }
        catch WalletRecordChange.missing { return nil }
        catch WalletRecordChange.corrupt { throw WalletCredentialError.failedToRead(errSecDecode) }
    }

    func saveWallet(id: String, data: Data) throws {
        try save(data: data, key: .wallet(id: id))
    }

    func updateWallet(id: String, data: Data) throws {
        try update(data: data, key: .wallet(id: id))
    }

    func removeWallet(id: String) throws {
        try removeData(forKey: .wallet(id: id))
    }

    private func update(data: Data, key: ItemKey) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.stringValue,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let status = update(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else { throw WalletCredentialError.failedToUpdate }
    }

    private func save(data: Data, key: ItemKey) throws {
        let query = saveQuery(data: data, key: key)
        let addStatus = add(query as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw WalletCredentialError.failedToSave(addStatus)
        }
    }

    private func saveQuery(data: Data, key: ItemKey) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.stringValue,
            kSecValueData as String: data,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    private func allStoredItemAttributes() throws -> [[String: Any]] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnData as String: false,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true
        ]
        var items: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &items)
        if status == errSecItemNotFound {
            return []
        }
        guard status == errSecSuccess,
              let items = items as? [[String: Any]] else {
            throw WalletCredentialError.failedToRead(
                status == errSecSuccess ? errSecDecode : status
            )
        }
        return items
    }

    private func removeData(forKey key: ItemKey) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.stringValue,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true
        ]
        let status = delete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw WalletCredentialError.failedToDelete(status)
        }
    }

    private func read(key: ItemKey) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key.stringValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrAccessGroup as String: accessGroup,
            kSecUseDataProtectionKeychain as String: true
        ]
        var item: CFTypeRef?
        let status = copyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = item as? Data else {
            throw WalletCredentialError.failedToRead(
                status == errSecSuccess ? errSecDecode : status
            )
        }
        return data
    }


}
