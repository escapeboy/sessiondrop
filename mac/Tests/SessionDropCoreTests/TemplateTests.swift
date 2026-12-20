import XCTest
@testable import SessionDropCore

final class TemplateClientTests: SessionDropTestCase {
    private func transport() -> ScriptedTransport {
        ScriptedTransport { cmd, _, _ in
            cmd == "deliver" ? .ok(#"{"level":"S","held":"no","v":1}"#) : .ok("{}")
        }
    }

    func testDeliverPassesTheTemplateOnStdinNotInTheCommandLine() async throws {
        let t = transport()
        _ = try await HelperClient(transport: t).deliver(session: "s_1", action: .send, text: "x",
                                                         template: "[SessionDrop] Ето: {files}\nБележка: {note}")
        XCTAssertFalse(t.calls[0].line.contains("--template"))
        XCTAssertFalse(t.calls[0].line.contains("Ето"))
        XCTAssertTrue(ShellWords.split(t.calls[0].line).contains("--input-json"))
        XCTAssertEqual(try deliverInput(t.calls[0]).template, "[SessionDrop] Ето: {files}\nБележка: {note}")
    }

    func testDeliverSecretsStayOutOfTheCommandLine() async throws {
        let t = transport()
        _ = try await HelperClient(transport: t).deliver(session: "s_1", paths: ["/tmp/a b"], text: "TOPSECRET-text",
                                                         note: "TOPSECRET-note", template: "[SessionDrop] TOPSECRET-tpl")
        let line = t.calls[0].line
        XCTAssertFalse(line.contains("TOPSECRET"))
        XCTAssertFalse(line.contains("--text") || line.contains("--note") || line.contains("--template"))
        XCTAssertEqual(ShellWords.split(line).filter { $0 == "--path" }.count, 1, "paths stay arguments")
        let j = try deliverInput(t.calls[0])
        XCTAssertEqual(j, DeliverInput(text: "TOPSECRET-text", note: "TOPSECRET-note", template: "[SessionDrop] TOPSECRET-tpl"))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(t.calls[0].input)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["text", "note", "template"])
    }

    func testNoTemplateMeansNoFlag() async throws {
        let t = transport()
        _ = try await HelperClient(transport: t).deliver(session: "s_1", text: "x")
        _ = try await HelperClient(transport: t).deliver(session: "s_1", text: "x", template: "")
        XCTAssertFalse(t.calls.contains { $0.line.contains("--template") })
        XCTAssertTrue(try t.calls.allSatisfy { try deliverInput($0).template == nil })
    }

    func testActionsPassTheirTemplateOnSendAndPaste() async throws {
        let t = transport()
        let a = Actions(helper: HelperClient(transport: t), clipboard: FakeClipboard(.text("hi")),
                        scratchDir: try tempDir("tpl"), template: "[SessionDrop] {text}")
        _ = try await a.send(session: "s_1", note: "n")
        _ = try await a.paste(session: "s_1")
        let lines = t.calls.map(\.line).filter { $0.contains(" deliver ") || $0.contains("deliver") }
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(try t.calls.allSatisfy { try deliverInput($0).template == "[SessionDrop] {text}" })
        XCTAssertFalse(lines.contains { $0.contains("[SessionDrop]") })
    }
}

@MainActor
final class TemplateSettingTests: SessionDropTestCase {
    func testHelperTemplateIsTheCurrentDefaultWhenNothingIsSavedAndTheSavedTextOtherwise() {
        let suite = "sessiondrop-tpl-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let s = SettingsModel(defaults: d)
        // the default is sent explicitly, not as "no flag": the helper on the machine does not know
        // the app's language, so without --template the message would come out in the helper's own
        XCTAssertEqual(s.helperTemplate, MessageTemplate.defaultText)
        XCTAssertTrue(s.setTemplate("[SessionDrop] Ето: {files} {note}"))
        XCTAssertEqual(SettingsModel(defaults: d).helperTemplate, "[SessionDrop] Ето: {files} {note}")
        XCTAssertFalse(s.setTemplate("без марка"))
        XCTAssertEqual(s.helperTemplate, "[SessionDrop] Ето: {files} {note}")
        s.resetTemplate()
        XCTAssertEqual(s.helperTemplate, MessageTemplate.defaultText)
        XCTAssertNil(d.string(forKey: "settings.template"))
        UILanguage.current = .en
        XCTAssertEqual(SettingsModel(defaults: d).helperTemplate, "[SessionDrop] Files from the owner:\n{files}\nNote: {note}")
        XCTAssertTrue(s.setTemplate("[SessionDrop] Ето: {files} {note}"))
        XCTAssertEqual(SettingsModel(defaults: d).helperTemplate, "[SessionDrop] Ето: {files} {note}", "a saved template is never touched")
    }

    func testTheSavedTemplateReachesTheHelperOnAnAction() async throws {
        let suite = "sessiondrop-tpl2-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: suite)!
        defer { d.removePersistentDomain(forName: suite) }
        let t = ScriptedTransport { cmd, _, _ in cmd == "deliver" ? .ok(#"{"level":"S","held":"no","v":1}"#) : .ok("{}") }
        let settings = SettingsModel.seeded(d)
        let m = AppModel(settings: settings, list: SessionListModel(), received: ReceivedModel(),
                         clipboard: FakeClipboard(.text("hello")), factory: { name, _ in
                             MachineBackend(name: name, transport: t, bundle: nil, receiveRoot: URL(fileURLWithPath: "/tmp"),
                                            ledger: nil)
                         })
        m.start(connect: false)
        let row = SessionRow(machine: "devbox", session: Session(key: "s_1", name: "x", deliver: ["socket"]))
        await m.activate(row, action: .send)
        // default setting: the current default goes explicitly (it was "no flag"); the helper on the
        // machine does not know the app's language, so the flag is what makes the message come out in it
        XCTAssertFalse(t.calls.last!.line.contains("--template"))
        XCTAssertEqual(try deliverInput(t.calls.last!).template, MessageTemplate.defaultText)
        settings.setTemplate("[SessionDrop] Ето: {text}")
        await m.activate(row, action: .send)
        XCTAssertEqual(try deliverInput(t.calls.last!).template, "[SessionDrop] Ето: {text}")
    }
}
