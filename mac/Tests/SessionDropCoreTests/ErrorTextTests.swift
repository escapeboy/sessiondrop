import XCTest
@testable import SessionDropCore

final class ErrorTextTests: SessionDropTestCase {
    func testNoDoubledPrefix() {
        XCTAssertEqual(errorText("Грешка при запис: диск"), "Грешка при запис: диск")
        XCTAssertEqual(errorText("няма връзка"), "Грешка: няма връзка")
    }
}
