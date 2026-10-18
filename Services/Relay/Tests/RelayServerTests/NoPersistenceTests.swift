import XCTest
import Foundation

/// 「不落库」承诺的**源码级**守卫。
///
/// 为什么用源码检查而不是运行时断言：运行时你能证明"这次没写"，证明不了"永远不写"。
/// 转发服务对用户的承诺是"无状态、不存储你的内容"，所以凡是能把字节写到磁盘上的 API
/// 都不允许出现在源码里——出现即红，和主仓的"出网面必须申报"同一设计。
final class NoPersistenceTests: XCTestCase {
    func testServerSourcesContainNoPersistenceAPIs() throws {
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/RelayServerTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 包根
            .appendingPathComponent("Sources/RelayServer")
        let files = try FileManager.default.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 0, "要扫到源码文件")

        let banned: [(api: String, why: String)] = [
            ("FileManager", "测试本文件除外：没有任何生产代码需要文件系统"),
            (".write(to", "不允许把字节写到磁盘"),
            ("FileHandle", "同上"),
            ("SQLite", "无数据库"),
            ("UserDefaults", "无偏好存储"),
            ("appendLine", "无日志文件"),
            ("JSONEncoder()", "不需要本地序列化存档（请求体用 JSONSerialization 处理后即刻转发）"),
        ]

        var offenders: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") { continue }
                for entry in banned where line.contains(entry.api) {
                    // 本测试文件自己是扫描器，允许出现这些词
                    if file.lastPathComponent == "NoPersistenceTests.swift" { continue }
                    offenders.append("\(file.lastPathComponent): \(trimmed) ← \(entry.why)")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty,
                      "转发服务必须无状态（不落库是给用户的承诺），以下代码引入了持久化：\n"
                      + offenders.joined(separator: "\n"))
    }
}
