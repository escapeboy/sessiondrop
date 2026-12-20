import XCTest
@testable import SessionDropCore

final class DiagnosticsTests: XCTestCase {
    func testTheReportHasVersionsAndStatesButNoSessionDetails() {
        let s = Session(key: "s_1", name: "secret-title", cwd: "/home/dev/private-project",
                        pid: 1, ccVersion: "2.1.353")
        let text = Diagnostics.report(appVersion: "0.2.0", build: "200", os: "Version 26.1", language: .en,
                                      dropAction: .paste, updaterOn: true,
                                      machines: [MachineState(name: "box", status: .connected, sessions: [s]),
                                                 MachineState(name: "far", status: .offline(reason: "timeout"))])
        XCTAssertTrue(text.contains("SessionDrop 0.2.0 (200)"))
        XCTAssertTrue(text.contains("- box: connected, 1 session(s), Claude Code 2.1.353"))
        XCTAssertTrue(text.contains("- far: offline (timeout), 0 session(s)"))
        XCTAssertFalse(text.contains("secret-title"))
        XCTAssertFalse(text.contains("private-project"))
    }
}
