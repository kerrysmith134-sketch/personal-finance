import XCTest
import Foundation
@testable import YuzhangProduct

/// 导出产物：**按钮点下去必须有东西出来，且用户能一眼认出是什么、什么时候导的。**
///
/// 这一组来自两个真实缺陷：「导出 CSV」只开面板不生成内容（面板里是空的）、
/// 「导出 JSON 备份」写完没有任何反馈。两者都属于"点了没反应"。
final class ExportNamingTests: XCTestCase {
    private var directory: URL!
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var date: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 10, hour: 15))!
    }

    /// 文件名要能看出**是什么导出、什么时候导的**，并且带对扩展名。
    func testFileNameIsSelfDescribing() {
        XCTAssertEqual(
            ExportNaming.fileName(kind: .transactionsCSV, date: date, calendar: calendar),
            "语账-账目-2026-10-10.csv"
        )
        XCTAssertEqual(
            ExportNaming.fileName(kind: .fullBackup, date: date, calendar: calendar),
            "语账-完整备份-2026-10-10.json"
        )
    }

    /// 不同日期导出不应互相覆盖（此前文件名固定，导出两次覆盖前一次）。
    func testDifferentDaysDoNotCollide() {
        let next = calendar.date(byAdding: .day, value: 1, to: date)!
        XCTAssertNotEqual(
            ExportNaming.fileName(kind: .fullBackup, date: date, calendar: calendar),
            ExportNaming.fileName(kind: .fullBackup, date: next, calendar: calendar)
        )
    }

    /// 真的写得出文件，内容一致（返回的是**文件 URL**，用户才能存成 .csv / 用表格打开）。
    func testWriteProducesARealFileWithContent() throws {
        let payload = "id,type,amount\n1,expense,12.34\n"
        let url = try ExportNaming.write(Data(payload.utf8), kind: .transactionsCSV, date: date, directory: directory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(url.pathExtension, "csv")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), payload)
    }

    /// 目录不可写时要**抛错**（调用方据此提示用户），不能静默成功。
    func testWriteThrowsWhenDirectoryIsUnwritable() {
        let bogus = URL(fileURLWithPath: "/definitely/not/writable/yz-export")
        XCTAssertThrowsError(
            try ExportNaming.write(Data("x".utf8), kind: .fullBackup, date: date, directory: bogus)
        )
    }
}
