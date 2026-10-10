import Foundation
import Security
import YuzhangProduct

/// Keychain 实现：API Key 这类密钥只应存在这里。
///
/// 为什么不用 UserDefaults：那只是容器里的一个明文 plist，越狱设备或备份提取都能读到。
/// 注意：模拟器与真机的 Keychain 都能在**没有额外 entitlement** 的情况下存取通用密码，
/// 所以这里不需要付费账号能力（项目用的是免费 Personal Team）。
final class KeychainSecretStore: SecretStoring, @unchecked Sendable {
    private let service: String

    init(service: String = "com.yuzhang.app.secrets") {
        self.service = service
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
    }

    @discardableResult
    func save(_ value: String, for key: String) -> Bool {
        let data = Data(value.utf8)
        // 先删后写：Keychain 的更新语义比较绕，删除 + 新增最不容易出错
        SecItemDelete(baseQuery(key) as CFDictionary)
        var query = baseQuery(key)
        query[kSecValueData as String] = data
        // 仅本机、解锁后可读、且不参与 iCloud 同步/备份恢复（密钥不该跟着走）
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func read(_ key: String) -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(_ key: String) {
        SecItemDelete(baseQuery(key) as CFDictionary)
    }
}
