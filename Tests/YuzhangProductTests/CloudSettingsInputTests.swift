import XCTest
import Foundation
@testable import YuzhangProduct

/// AppModel 拆分第五批（设置域）：**云连接测试的输入校验** + **密钥搬迁的安全语义**。
///
/// 为什么：这两块此前只有 App 层内联逻辑（`testCloudConnection` 的 guard、
/// `SecretMigration` 无专属测试）。前者对坏地址的判定太松——`URL(string:)`
/// 对相对串（"abc"）也会成功，于是用户拿着坏地址点「测试连接」，
/// 得到的是一条看不懂的网络错误而不是"地址格式不对"。后者是**密钥安全**路径：
/// 搬迁时若在确认安全存储读得回来之前就删掉明文，等于密钥两边都没了。
final class CloudSettingsInputTests: XCTestCase {
    // MARK: - 轮 A：连接测试输入校验

    func testValidInputsAreTrimmedAndAccepted() throws {
        let config = try XCTUnwrap(CloudConnectionInput.validate(
            baseURLText: "  https://api.deepseek.com/v1 \n",
            apiKeyText: " sk-abc \n",
            modelText: " deepseek-chat "
        ).successValue)
        XCTAssertEqual(config.baseURL.absoluteString, "https://api.deepseek.com/v1")
        XCTAssertEqual(config.apiKey, "sk-abc")
        XCTAssertEqual(config.model, "deepseek-chat")
    }

    /// 空/纯空白 → 明确说是哪一项没填（不要笼统"都填上"）。
    func testMissingFieldsAreNamed() {
        let emptyURL = CloudConnectionInput.validate(baseURLText: "  ", apiKeyText: "k", modelText: "m")
        XCTAssertEqual(emptyURL.failureValue?.field, "地址")
        let emptyKey = CloudConnectionInput.validate(baseURLText: "https://api.x.com", apiKeyText: " \n ", modelText: "m")
        XCTAssertEqual(emptyKey.failureValue?.field, "Key")
        let emptyModel = CloudConnectionInput.validate(baseURLText: "https://api.x.com", apiKeyText: "k", modelText: "")
        XCTAssertEqual(emptyModel.failureValue?.field, "模型名")
    }

    /// **相对串/非 http(s) 协议/缺主机**都要判为格式错误——
    /// `URL(string:)` 对这些都返回非 nil，不能拿它当"合法"。
    func testStructurallyInvalidURLsAreRejected() {
        for bad in ["abc", "/v1", "ftp://api.x.com", "https://", "http://", "javascript:alert(1)"] {
            let result = CloudConnectionInput.validate(baseURLText: bad, apiKeyText: "k", modelText: "m")
            XCTAssertEqual(result.failureValue?.field, "地址", "应判为地址格式错误：\(bad)")
        }
    }

    /// 失败文案必须可行动（告诉用户改成什么样），且不含技术术语/英文枚举名。
    func testFailureMessagesAreActionable() {
        let invalid = CloudConnectionInput.validate(baseURLText: "abc", apiKeyText: "k", modelText: "m")
        let text = invalid.failureValue?.message ?? ""
        XCTAssertTrue(text.contains("http"), "要说明协议：\(text)")
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
        XCTAssertFalse(text.contains("URL(string"), text)
        XCTAssertFalse(text.contains("scheme"), text)
        let missing = CloudConnectionInput.validate(baseURLText: "", apiKeyText: "k", modelText: "m")
        XCTAssertTrue((missing.failureValue?.message ?? "").contains("地址"), missing.failureValue?.message ?? "")
    }

    // MARK: - 轮 B：密钥搬迁（明文 → 安全存储）的安全语义

    private final class FakeSecretStore: SecretStoring, @unchecked Sendable {
        var storage: [String: String] = [:]
        var saveSucceeds = true
        /// 模拟"写成功但读回来不一样"（Keychain 行为异常/被截断）。
        var corruptReadBack = false
        private(set) var saveCalls = 0

        @discardableResult
        func save(_ value: String, for key: String) -> Bool {
            saveCalls += 1
            guard saveSucceeds else { return false }
            storage[key] = corruptReadBack ? "corrupted" : value
            return true
        }
        func read(_ key: String) -> String? { storage[key] }
        func delete(_ key: String) { storage.removeValue(forKey: key) }
    }

    private func defaults(_ suite: String) -> UserDefaults { UserDefaults(suiteName: suite)! }

    func testMigrationMovesPlaintextToSecureStoreAndClearsIt() {
        let suite = "secret.migration.ok.\(UUID().uuidString)"
        let d = defaults(suite)
        d.set("sk-legacy", forKey: SecretMigration.defaultsKey)
        let store = FakeSecretStore()

        XCTAssertTrue(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: store, defaults: d
        ))
        XCTAssertEqual(store.read(SecretMigration.defaultsKey), "sk-legacy", "安全存储里要读得回")
        XCTAssertNil(d.string(forKey: SecretMigration.defaultsKey), "确认读得回之后才删明文")
        d.removePersistentDomain(forName: suite)
    }

    /// 写失败 → **明文必须保留**（宁可暂时还在旧位置，也不能让密钥"两边都没了"）。
    func testMigrationKeepsPlaintextWhenSecureSaveFails() {
        let suite = "secret.migration.fail.\(UUID().uuidString)"
        let d = defaults(suite)
        d.set("sk-legacy", forKey: SecretMigration.defaultsKey)
        let store = FakeSecretStore()
        store.saveSucceeds = false

        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: store, defaults: d
        ))
        XCTAssertEqual(d.string(forKey: SecretMigration.defaultsKey), "sk-legacy")
        d.removePersistentDomain(forName: suite)
    }

    /// 写成功但**读回不一致** → 同样不能删明文（安全存储里可能根本没存对）。
    func testMigrationKeepsPlaintextWhenReadBackMismatches() {
        let suite = "secret.migration.corrupt.\(UUID().uuidString)"
        let d = defaults(suite)
        d.set("sk-legacy", forKey: SecretMigration.defaultsKey)
        let store = FakeSecretStore()
        store.corruptReadBack = true

        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: store, defaults: d
        ))
        XCTAssertEqual(d.string(forKey: SecretMigration.defaultsKey), "sk-legacy")
        d.removePersistentDomain(forName: suite)
    }

    /// 没有明文 / 空串：不写安全存储、不报成功（幂等，重复调用无副作用）。
    func testMigrationNoOpsWithoutLegacyValue() {
        let suite = "secret.migration.empty.\(UUID().uuidString)"
        let d = defaults(suite)
        let store = FakeSecretStore()

        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: store, defaults: d
        ))
        XCTAssertEqual(store.saveCalls, 0, "没有值时不该白写一次安全存储")

        d.set("", forKey: SecretMigration.defaultsKey)
        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: store, defaults: d
        ))
        XCTAssertEqual(store.saveCalls, 0)
        d.removePersistentDomain(forName: suite)
    }
}

private extension Character {
    var isCJK: Bool { isASCII == false && isLetter }
}

extension Result {
    var successValue: Success? {
        if case .success(let value) = self { return value }
        return nil
    }
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
