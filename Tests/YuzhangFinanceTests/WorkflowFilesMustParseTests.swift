import XCTest
import Foundation

/// CI 配置守卫：`.github/workflows/*.yml` 必须**能被解析**，且结构是 GitHub 能跑的。
///
/// 为什么需要这份测试：GitHub 对解析失败的工作流文件的处理是——**每次 push 生成一个
/// 零 Job、零 Check Run、同秒完成的"失败"运行**，页面上只显示红叉，不给任何日志。
/// 2026-11-17 一次提交把 Job 名写成裸的 `gate.sh: build + …`（YAML 当成嵌套映射）、
/// 另一个文件的 python 片段有一行顶格把 `run: |` 块截断——于是 **整个 CI 门禁
/// （swift test / iOS 编译 / StoreKit E2E / gate.sh）静默死亡 6 周**，
/// 直到外部审计指出"CI 失败"才发现工作流根本没启动过。
///
/// 本地门禁（`scripts/gate.sh` → `swift test`）先于每次 push 运行，所以守卫放在这里：
/// 工作流坏在本地就红，而不是推上去以后无声无息。
///
/// 解析器用系统自带的 ruby（Psych）——与 GitHub 同为 YAML 1.1 语义（`on:` 解析为 `true`）；
/// 机器上没有 ruby 时**失败而不是跳过**（静默跳过正是这次事故的形态）。
final class WorkflowFilesMustParseTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var workflowsDirectory: URL {
        repositoryRoot.appendingPathComponent(".github/workflows")
    }

    private struct WorkflowFile {
        let name: String
        let url: URL
    }

    private enum CheckError: Error, CustomStringConvertible {
        case rubyMissing(String)
        case parseFailed(file: String, stderr: String)
        case malformed(file: String, reason: String)

        var description: String {
            switch self {
            case .rubyMissing(let path):
                return "找不到系统 ruby（\(path)）——CI 配置守卫无法运行。不要跳过：请修复环境后重跑。"
            case .parseFailed(let file, let stderr):
                return "\(file) 解析失败（GitHub 会给它生成零 Job 的失败运行、不给日志）：\n\(stderr)"
            case .malformed(let file, let reason):
                return "\(file) 结构不对：\(reason)"
            }
        }
    }

    /// 跑一段命令，返回 (退出码, stdout, stderr)。
    private func run(_ executable: String, _ arguments: [String]) -> (Int32, String, String)? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }

    private func workflowFiles() throws -> [WorkflowFile] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: workflowsDirectory, includingPropertiesForKeys: nil
        )
        return urls
            .filter { $0.pathExtension == "yml" || $0.pathExtension == "yaml" }
            .map { WorkflowFile(name: $0.lastPathComponent, url: $0) }
            .sorted { $0.name < $1.name }
    }

    /// 解析单个工作流文件为字典（经 ruby → JSON）。解析失败即抛错。
    private func parse(_ file: WorkflowFile) throws -> [String: Any] {
        // Psych 把 `on:` 当作 YAML 1.1 布尔键 true，to_json 会输出成 "true" 键——与 GitHub 行为一致。
        let script = "require 'yaml'; require 'json'; puts YAML.load_file(ARGV[0]).to_json"
        guard let (status, stdout, stderr) = run("/usr/bin/ruby", ["-e", script, file.url.path]) else {
            throw CheckError.rubyMissing("/usr/bin/ruby")
        }
        guard status == 0 else {
            throw CheckError.parseFailed(file: file.name, stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let data = stdout.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            throw CheckError.malformed(file: file.name, reason: "解析结果不是 YAML 映射")
        }
        return dictionary
    }

    // 第 93 轮：三个工作流文件都在，且都能解析（这就是 11-17 那次事故的回归面）。
    func testEveryWorkflowFileParses() throws {
        let files = try workflowFiles()
        XCTAssertFalse(files.isEmpty, ".github/workflows 下没有任何工作流——CI 配置丢了？")
        let expected = ["benchmark.yml", "ci.yml", "ui-nightly.yml"]
        for name in expected {
            XCTAssertTrue(files.contains { $0.name == name }, "缺少工作流文件 \(name)")
        }
        for file in files {
            let document = try parse(file)
            XCTAssertNotNil(document["name"], "\(file.name) 没有 name")
        }
    }

    // 第 94 轮：每个 job 都要有 runs-on 和非空 steps——否则 GitHub 拒绝运行（零 Job 失败）。
    func testEveryJobHasRunnerAndSteps() throws {
        for file in try workflowFiles() {
            let document = try parse(file)
            guard let jobs = document["jobs"] as? [String: Any], !jobs.isEmpty else {
                XCTFail("\(file.name) 没有 jobs")
                continue
            }
            for (jobName, raw) in jobs {
                guard let job = raw as? [String: Any] else {
                    XCTFail("\(file.name) / \(jobName)：job 不是映射")
                    continue
                }
                XCTAssertTrue(job["runs-on"] is String, "\(file.name) / \(jobName)：缺 runs-on")
                let steps = job["steps"] as? [[String: Any]]
                XCTAssertTrue((steps?.isEmpty == false), "\(file.name) / \(jobName)：steps 为空")
            }
        }
    }

    // 第 95 轮：触发器必须存在（`on:` 在 YAML 1.1 下是 `true` 键，两种都接受）。
    func testEveryWorkflowHasTriggers() throws {
        for file in try workflowFiles() {
            let document = try parse(file)
            let hasTriggers = document["on"] != nil || document["true"] != nil
            XCTAssertTrue(hasTriggers, "\(file.name) 没有触发器（on:）")
        }
    }

    // 第 96 轮：本次事故的精确形态——**裸冒号**。任何 `name:`/`run:` 之外的字符串值
    // 不该出现 "字串: 字串" 又没加引号的情况；用正则扫出未加引号的 `key: value: more`。
    // （解析能过但语义歧义的情况极少；这一条专门钉住 Job 名这种常被忽略的位置。）
    func testNoUnquotedColonSpaceInPlainScalars() throws {
        // 行内 `key: something: else` 形态（值以非引号开头且中间含 ": "）。
        let pattern = try NSRegularExpression(pattern: #"^\s*(?:-\s+)?[A-Za-z_][\w-]*:\s+[^"'|>\[\{][^#\n]*?:\s+"#)
        for file in try workflowFiles() {
            let text = try String(contentsOf: file.url, encoding: .utf8)
            let lines = text.components(separatedBy: .newlines)
            var inBlockScalar = false
            var blockIndent = 0
            for (index, line) in lines.enumerated() {
                let indent = line.prefix(while: { $0 == " " }).count
                if inBlockScalar {
                    // 块内：缩进回落到块外才结束块。
                    if line.trimmingCharacters(in: .whitespaces).isEmpty || indent >= blockIndent { continue }
                    inBlockScalar = false
                }
                if line.contains(": |") || line.contains(": >") {
                    inBlockScalar = true
                    blockIndent = indent + 2
                    continue
                }
                let range = NSRange(line.startIndex..., in: line)
                if pattern.firstMatch(in: line, range: range) != nil {
                    XCTFail("\(file.name):\(index + 1) 疑似未加引号的冒号（会让 YAML 解析失败）：\(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
    }

    // 第 97 轮：`run: |` 块被截断的事故形态（ui-nightly：python 片段里一行顶格）。
    // 按 YAML 语义，任何回退缩进都是**合法**的块结束——所以不能判"块内缩进不足"。
    // 精确判据是它的后果：工作流里**顶格行只可能是顶层键或注释**；脚本行一旦顶格，
    // 就会以 `import itertools` 这种形态出现在第 0 列。
    func testColumnZeroLinesAreOnlyTopLevelKeysOrComments() throws {
        let topLevelKeys = ["name:", "on:", "true:", "run-name:", "env:", "jobs:", "permissions:",
                            "concurrency:", "defaults:", "concurrency:"]
        for file in try workflowFiles() {
            let text = try String(contentsOf: file.url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                guard line.first != " ", line.first != "\t", line.first != "-" else { continue }
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
                let isTopLevelKey = topLevelKeys.contains { trimmed.hasPrefix($0) }
                XCTAssertTrue(isTopLevelKey,
                              "\(file.name):\(index + 1) 顶格行不是顶层键——很可能是 `run: |` 块被截断了（整个工作流会解析失败）：\(trimmed)")
            }
        }
    }

    // 第 98 轮：装了 actionlint 就顺带跑（没装不跳过解析，只是少一层）；它还会查
    // action 版本、runner 标签、表达式语法——这些是 ruby 解析查不到的。
    func testActionlintPassesWhenInstalled() throws {
        let candidates = ["/opt/homebrew/bin/actionlint", "/usr/local/bin/actionlint"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("未安装 actionlint（brew install actionlint）——解析守卫仍由上面几条覆盖")
        }
        for file in try workflowFiles() {
            guard let (status, _, output) = run(path, [file.url.path]) else {
                throw XCTSkip("actionlint 无法启动")
            }
            XCTAssertEqual(status, 0, "actionlint 报错：\n\(output)")
        }
    }
}
