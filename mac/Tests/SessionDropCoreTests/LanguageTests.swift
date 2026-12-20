import Foundation
import XCTest
@testable import SessionDropCore

// English UI text and the choice of language. The base class starts every test in Bulgarian.

final class LanguageTests: SessionDropTestCase {
    func testDetectEnvOverridesTheSystemLanguage() {
        XCTAssertEqual(UILanguage.detect(env: "bg", preferred: ["en-US"]), .bg)
        XCTAssertEqual(UILanguage.detect(env: "en", preferred: ["bg-BG"]), .en)
        XCTAssertEqual(UILanguage.detect(env: "EN", preferred: ["bg-BG"]), .en)
    }

    func testDetectFollowsTheFirstPreferredLanguage() {
        XCTAssertEqual(UILanguage.detect(env: nil, preferred: ["bg-BG", "en-US"]), .bg)
        XCTAssertEqual(UILanguage.detect(env: nil, preferred: ["bg"]), .bg)
        XCTAssertEqual(UILanguage.detect(env: nil, preferred: ["en-US", "bg-BG"]), .en)
        XCTAssertEqual(UILanguage.detect(env: nil, preferred: ["de-DE"]), .en)
    }

    func testDetectDefaultsToEnglish() {
        XCTAssertEqual(UILanguage.detect(env: nil, preferred: []), .en)
        XCTAssertEqual(UILanguage.detect(env: "", preferred: []), .en)
        XCTAssertEqual(UILanguage.detect(env: "fr", preferred: ["en-GB"]), .en)
    }

    func testTrPicksByTheCurrentLanguage() {
        XCTAssertEqual(tr("да", "yes"), "да")
        UILanguage.current = .en
        XCTAssertEqual(tr("да", "yes"), "yes")
    }

    func testRowResultInEnglish() {
        UILanguage.current = .en
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "T")).text, "Pasted into the input line")
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "S", held: "no")).text, "Sent as a message")
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "C")).text, "Uploaded, path is on the clipboard")
        XCTAssertEqual(RowFeedback.clipboardEmpty.text, "The clipboard is empty")
    }

    func testErrorTextDoesNotDoubleTheWordInEnglish() {
        UILanguage.current = .en
        XCTAssertEqual(errorText("Host not found"), "Error: Host not found")
        XCTAssertEqual(errorText("Error: mixed content"), "Error: mixed content")
        XCTAssertEqual(RowFeedback.mixed.text, "Error: mixed content")
    }

    func testSettingsErrorInEnglish() {
        UILanguage.current = .en
        XCTAssertEqual(SettingsError.duplicateMachine.description, "Already added")
        XCTAssertEqual(SettingsError.emptyMachine.description, "Enter an SSH alias")
        XCTAssertEqual(SettingsError.templateMustStartWithSessionDrop.description, "The template must start with [SessionDrop]")
    }

    func testDefaultTemplateInEnglishStillStartsWithTheSessionDropMark() {
        UILanguage.current = .en
        XCTAssertEqual(MessageTemplate.defaultText, "[SessionDrop] Files from the owner:\n{files}\nNote: {note}")
        XCTAssertNil(MessageTemplate.validate(MessageTemplate.defaultText))
        UILanguage.current = .bg
        XCTAssertEqual(MessageTemplate.defaultText, "[SessionDrop] Файлове от собственика:\n{files}\nБележка: {note}")
        XCTAssertNil(MessageTemplate.validate(MessageTemplate.defaultText))
    }
}
