import XCTest
@testable import AirSyncCore

final class DiagnosticLogTests: XCTestCase {
    @MainActor
    func testLocalDateOffsetAndAppendAcrossLaunches() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-28T17:46:14Z"))
        let taipei = try XCTUnwrap(TimeZone(identifier: "Asia/Taipei"))
        let pacific = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let first = DiagnosticLog(directory: directory)
        let line = first.append("first", at: date, timeZone: taipei)
        first.flush()
        let second = DiagnosticLog(directory: directory)
        let later = second.append("second", at: date, timeZone: taipei)
        let local = second.append("after zone change", at: date, timeZone: pacific)
        second.flush()
        XCTAssertEqual(line, "[2026-11-29 01:46:14.000 +08:00] first")
        XCTAssertEqual(local, "[2026-11-28 09:46:14.000 -08:00] after zone change")
        let nextDay = directory.appendingPathComponent("AirSync-2026-11-29.log")
        XCTAssertEqual(try String(contentsOf: nextDay, encoding: .utf8), line + "\n" + later + "\n")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("AirSync-2026-11-28.log"), encoding: .utf8), local + "\n")
        let attrs = try FileManager.default.attributesOfItem(atPath: nextDay.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
    }
}
