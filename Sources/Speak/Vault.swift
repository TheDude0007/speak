import Foundation
import CryptoKit
import Security

/// Encryption at rest for everything Speak keeps about you: dictation history and
/// your voice profile. AES-256-GCM with a random key that lives only in this Mac's
/// Keychain (this-device-only: not in iCloud Keychain, not in backups that leave the
/// device). Files are written atomically with owner-only permissions (0600).
/// If the key is ever lost, the data is simply unreadable and Speak starts fresh.
enum Vault {
    private static let service = "com.gemnisound.speak"
    private static let account = "vault-key-v1"
    private static var cached: SymmetricKey?
    private static let lock = NSLock()

    static var key: SymmetricKey? {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true]
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data, d.count == 32 {
            cached = SymmetricKey(data: d)
            return cached
        }
        let k = SymmetricKey(size: .bits256)
        let raw = k.withUnsafeBytes { Data($0) }
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service,
                                  kSecAttrAccount as String: account,
                                  kSecValueData as String: raw,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { return nil }
        cached = k
        return k
    }

    @discardableResult
    static func write(_ data: Data, to url: URL) -> Bool {
        guard let key, let sealed = try? AES.GCM.seal(data, using: key).combined else {
            Log.write("vault: no key, \(url.lastPathComponent) not saved")
            return false
        }
        do {
            try sealed.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            Log.write("vault: write failed \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    static func read(_ url: URL) -> Data? {
        guard let blob = try? Data(contentsOf: url), let key,
              let box = try? AES.GCM.SealedBox(combined: blob) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }

    /// Overwrite then delete (best effort on APFS; the file was plaintext, so make it go).
    static func shred(_ url: URL) {
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int), size > 0,
           let h = try? FileHandle(forWritingTo: url) {
            try? h.write(contentsOf: Data(count: size)); try? h.synchronize(); try? h.close()
        }
        try? FileManager.default.removeItem(at: url)
    }
}
