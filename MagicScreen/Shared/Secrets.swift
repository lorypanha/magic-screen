import Foundation
import Security

/// Remembers the devices that were linked before.
protocol SecretStore: AnyObject {
    func secret(for id: String) -> Data?
    func save(_ secret: Data, for id: String)
}

#if os(macOS) || targetEnvironment(macCatalyst)
/// On the Mac: a file only this account can read. The keychain ties an item to one exact build of an app signed with a local certificate,
/// so after every update macOS would hold the link up to ask for a password.
final class SavedSecrets: SecretStore {
    private static let lock = NSLock()
    private let file: URL = {
        let id = Bundle.main.bundleIdentifier ?? "local.magicscreen"
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(id == "local.magicscreen" ? "Magic Screen" : id).appendingPathComponent("devices.plist")
    }()
    private func all() -> [String: Data] { (try? Data(contentsOf: file)).flatMap { try? PropertyListDecoder().decode([String: Data].self, from: $0) } ?? [:] }

    func secret(for id: String) -> Data? { Self.lock.lock(); defer { Self.lock.unlock() }; return all()[id] }

    func save(_ secret: Data, for id: String) {
        Self.lock.lock(); defer { Self.lock.unlock() }
        var a = all(); a[id] = secret
        let e = PropertyListEncoder(); e.outputFormat = .binary
        let f = FileManager.default, dir = file.deletingLastPathComponent(), temp = dir.appendingPathComponent("devices.new")
        do {
            try f.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Private from its first moment, then put in place whole.
            guard f.createFile(atPath: temp.path, contents: try e.encode(a), attributes: [.posixPermissions: 0o600]), rename(temp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch { NSLog("Magic Screen: could not remember this device (\(error))") }
    }
}
#else
/// On the iPad or iPhone: the keychain, which never leaves the device.
final class SavedSecrets: SecretStore {
    private func query(_ id: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "Magic Screen", kSecAttrAccount: id] }

    func secret(for id: String) -> Data? {
        var q = query(id); q[kSecReturnData] = true
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    func save(_ secret: Data, for id: String) {
        SecItemDelete(query(id) as CFDictionary)
        var q = query(id); q[kSecValueData] = secret; q[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let s = SecItemAdd(q as CFDictionary, nil)
        if s != errSecSuccess { NSLog("Magic Screen: could not remember this device (\(s))") }
    }
}
#endif

/// A random name for this copy of the app. It says nothing about the person.
enum Me {
    static var id: String {
        if let s = UserDefaults.standard.string(forKey: "deviceID") { return s }
        let s = UUID().uuidString; UserDefaults.standard.set(s, forKey: "deviceID"); return s
    }
}
