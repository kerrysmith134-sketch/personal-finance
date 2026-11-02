import XCTest

/// INV-17（时间可重放）的源码卫生：**引擎逻辑体里不许直接读墙钟**。
///
/// 规则：`YuzhangDomain` 与 `YuzhangFinance` 里出现裸 `Date()` 只允许两种形态——
///   1. 默认参数 `reference: Date = Date()`（调用方注入，App 层全传 `clock.now()`）；
///   2. 闭包注入 `now: @escaping () -> Date = { Date() }`。
/// 逻辑体里出现（`let x = Date()`、`occurredAt: Date()` 等）→ 测试红。
///
/// 为什么不做 120 处全扫：App 层的 97 处是 UI 展示（"今天"高亮、图表区间），
/// 那里的"当前时间"就是产品语义，可重放性只约束**引擎与存储**。
/// 盲扫会把大量无害调用点搅进来，风险远大于收益（评审意见第 11 项的落点）。
final class NoNakedClockInEnginesTests: XCTestCase {

    /// 允许的形态：默认参数、闭包注入。
    private let allowedPatterns: [NSRegularExpression] = [
        #":\s*Date\s*=\s*Date\(\)"#,            // reference: Date = Date()
        #"\(\s*Date\(\)\s*\)\s*=\s*\{?\s*Date\(\)"#, // 闭包默认 { Date() }
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private func violations(in directory: String, repositoryRoot: URL) throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: repositoryRoot.appendingPathComponent(directory), includingPropertiesForKeys: nil)!
        var offenders: [String] = []
        for case let file as URL in enumerator {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.contains("Date()"), !trimmed.hasPrefix("//"), !trimmed.hasPrefix("///") else { continue }
                let isAllowed = allowedPatterns.contains { regex in
                    regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
                }
                if !isAllowed {
                    let relative = file.path.replacingOccurrences(of: repositoryRoot.path + "/", with: "")
                    offenders.append("\(relative):\(index + 1)  \(trimmed)")
                }
            }
        }
        return offenders
    }

    // 第 54 轮：Domain 引擎层。
    func testDomainHasNoNakedClockInLogic() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/YuzhangFinanceTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let offenders = try violations(in: "Sources/YuzhangDomain", repositoryRoot: root)
        XCTAssertTrue(offenders.isEmpty,
                      "Domain 逻辑体出现裸 Date()（只允许默认参数形态）：\n" + offenders.joined(separator: "\n"))
    }

    // 第 55 轮：Finance 引擎层（含 Intelligence）。
    func testFinanceHasNoNakedClockInLogic() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let offenders = try violations(in: "Sources/YuzhangFinance", repositoryRoot: root)
        XCTAssertTrue(offenders.isEmpty,
                      "Finance 逻辑体出现裸 Date()（只允许默认参数形态）：\n" + offenders.joined(separator: "\n"))
    }
}
