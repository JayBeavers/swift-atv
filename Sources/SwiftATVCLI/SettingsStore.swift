import Foundation
import SwiftATV

#if canImport(Security)
    import Security
#endif

/// Persistent storage for the tool's `ATVSettingsVault`.
public protocol SettingsStore: Sendable {
    /// Human-readable location, shown after pairing.
    var location: String { get }
    func load() throws -> ATVSettingsVault
    func save(_ vault: ATVSettingsVault) throws
}

/// A JSON vault file, created owner-only (0600) because it holds pairing credentials.
public struct FileSettingsStore: SettingsStore {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// `~/.swift-atv/settings.json`, the counterpart of pyatv's `~/.pyatv.conf`.
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".swift-atv", isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    public var location: String { url.path }

    public func load() throws -> ATVSettingsVault {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ATVSettingsVault()
        }
        do {
            return try JSONDecoder().decode(ATVSettingsVault.self, from: Data(contentsOf: url))
        } catch {
            throw CLIError.settings("cannot read \(url.path): \(error.localizedDescription)")
        }
    }

    public func save(_ vault: ATVSettingsVault) throws {
        let manager = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        do {
            try manager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            guard
                manager.createFile(
                    atPath: temporary.path,
                    contents: try VaultCoding.encode(vault),
                    attributes: [.posixPermissions: 0o600]
                )
            else {
                throw CLIError.settings("cannot create \(temporary.path)")
            }
            if rename(temporary.path, url.path) != 0 {
                throw CLIError.settings("cannot replace \(url.path): \(String(cString: strerror(errno)))")
            }
        } catch {
            try? manager.removeItem(at: temporary)
            if let cliError = error as? CLIError { throw cliError }
            throw CLIError.settings("cannot write \(url.path): \(error.localizedDescription)")
        }
    }
}

enum VaultCoding {
    static func encode(_ vault: ATVSettingsVault) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(vault)
    }
}

#if canImport(Security) && os(macOS)
    /// The vault as one generic-password item in the login Keychain.
    public struct KeychainSettingsStore: SettingsStore {
        public let service: String
        public let account: String

        public init(service: String = "swift-atv", account: String = "settings-vault") {
            self.service = service
            self.account = account
        }

        public var location: String { "Keychain item \(service)/\(account)" }

        private var query: [String: Any] {
            [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
        }

        public func load() throws -> ATVSettingsVault {
            var request = query
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &item)
            if status == errSecItemNotFound { return ATVSettingsVault() }
            guard status == errSecSuccess, let data = item as? Data else {
                throw CLIError.settings("Keychain read failed (\(status))")
            }
            do {
                return try JSONDecoder().decode(ATVSettingsVault.self, from: data)
            } catch {
                throw CLIError.settings("Keychain item is not a settings vault: \(error.localizedDescription)")
            }
        }

        public func save(_ vault: ATVSettingsVault) throws {
            let data = try VaultCoding.encode(vault)
            let update = [kSecValueData as String: data]
            var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var add = query
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                status = SecItemAdd(add as CFDictionary, nil)
            }
            guard status == errSecSuccess else {
                throw CLIError.settings("Keychain write failed (\(status))")
            }
        }
    }
#endif
