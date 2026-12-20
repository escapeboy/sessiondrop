import XCTest
@testable import SessionDropCore

final class PresentationTests: SessionDropTestCase {
    private func session(state: String = "idle", deliver: [String] = ["tmux", "socket"], inbound: String = "prompting",
                         waitingFor: String? = nil) -> Session {
        Session(key: "s_1", name: "webshop", cwd: "/home/dev/code/webshop", project: "webshop", state: state,
                waitingFor: waitingFor, tmux: TmuxTarget(session: "webshop", window: "1", pane: "%1"),
                socket: true, deliver: deliver, inbound: inbound)
    }

    // design §2: level words

    func testPasteWithTmuxIsLevelT() {
        let p = DeliveryPlanner.plan(for: session(), action: .paste)
        XCTAssertEqual(p.level, .tmux)
        XCTAssertEqual(p.text, "→ в реда за въвеждане")
        XCTAssertFalse(p.isWarning)
    }

    func testSendWithSocketIsLevelS() {
        let p = DeliveryPlanner.plan(for: session(), action: .send)
        XCTAssertEqual(p.level, .socket)
        XCTAssertEqual(p.text, "→ като съобщение")
    }

    func testPasteWithoutTmuxFallsToSocketAndWithoutBothToClipboard() {
        XCTAssertEqual(DeliveryPlanner.plan(for: session(deliver: ["socket"]), action: .paste).level, .socket)
        let c = DeliveryPlanner.plan(for: session(deliver: []), action: .paste)
        XCTAssertEqual(c.level, .clipboard)
        XCTAssertEqual(c.text, "→ само clipboard")
    }

    func testSendWithoutSocketFallsToTmux() {
        XCTAssertEqual(DeliveryPlanner.plan(for: session(deliver: ["tmux"]), action: .send).level, .tmux)
    }

    func testWaitingSessionNeverGetsTmuxAndSaysWhy() {
        let p = DeliveryPlanner.plan(for: session(state: "waiting", waitingFor: "permission prompt"), action: .paste)
        XCTAssertEqual(p.level, .socket)
        XCTAssertEqual(p.text, "→ като съобщение · сесията чака отговор")
        XCTAssertFalse(p.isWarning)
        let onlyTmux = DeliveryPlanner.plan(for: session(state: "waiting", deliver: ["tmux"]), action: .paste)
        XCTAssertEqual(onlyTmux.level, .clipboard)
    }

    func testHeldWarningsOnlyForLevelS() {
        let held = DeliveryPlanner.plan(for: session(inbound: "bypass-held"), action: .send)
        XCTAssertEqual(held.text, "→ като съобщение · чака одобрение")
        XCTAssertTrue(held.isWarning)
        let maybe = DeliveryPlanner.plan(for: session(inbound: "unknown"), action: .send)
        XCTAssertEqual(maybe.text, "→ като съобщение · може да чака одобрение")
        XCTAssertTrue(maybe.isWarning)
        // accept and prompting: no warning
        XCTAssertFalse(DeliveryPlanner.plan(for: session(inbound: "accept"), action: .send).isWarning)
        XCTAssertFalse(DeliveryPlanner.plan(for: session(inbound: "prompting"), action: .send).isWarning)
        // paste goes to tmux: held does not apply
        let t = DeliveryPlanner.plan(for: session(inbound: "bypass-held"), action: .paste)
        XCTAssertEqual(t.text, "→ в реда за въвеждане")
    }

    // design §2: state badge

    func testStateTexts() {
        func row(_ s: Session) -> SessionRow { SessionRow(machine: "devbox", session: s) }
        XCTAssertEqual(row(session(state: "idle")).stateText, "В покой")
        XCTAssertEqual(row(session(state: "busy")).stateText, "Заета")
        XCTAssertEqual(row(session(state: "waiting", waitingFor: "permission prompt")).stateText, "Чака: permission prompt")
        XCTAssertEqual(row(session(state: "unknown")).stateText, "Състоянието е неизвестно")
        XCTAssertEqual(row(session(state: "idle")).stateSymbol, "circle.fill")
    }

    func testSubtitleShortensHomeAndLongPaths() {
        XCTAssertEqual(SessionRow.shorten("/home/dev/code/webshop"), "~/code/webshop")
        XCTAssertEqual(SessionRow.shorten("/Users/dev"), "~")
        XCTAssertEqual(SessionRow.shorten("/home/dev/src/sessiondrop/e2e-work/phase3rec/sessiondrop-e2e-rec"), "~/src/…/sessiondrop-e2e-rec")
        let r = SessionRow(machine: "devbox", session: session())
        XCTAssertEqual(r.subtitle, "webshop · ~/code/webshop")
        XCTAssertEqual(r.fullPath, "/home/dev/code/webshop")
    }

    func testAccessibilityLabel() {
        let r = SessionRow(machine: "devbox", session: session())
        XCTAssertEqual(r.accessibilityLabel(action: .paste), "webshop, проект webshop, в покой, ще се постави в реда за въвеждане")
        let held = SessionRow(machine: "devbox", session: session(inbound: "bypass-held"))
        XCTAssertEqual(held.accessibilityLabel(action: .send),
                       "webshop, проект webshop, в покой, ще се изпрати като съобщение, чака одобрение")
    }

    // design §3: results

    func testSuccessTexts() {
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "T")).text, "Поставено в реда за въвеждане")
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "S", held: "no")).text, "Изпратено като съобщение")
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "C")).text, "Качено, пътят е в clipboard-а")
        XCTAssertEqual(RowFeedback.from(result: ActionResult(level: "C")).symbol, "doc.on.clipboard")
    }

    func testHeldResultsAreOrangeAndLastTenSeconds() {
        for h in ["yes", "expected"] {
            let f = RowFeedback.from(result: ActionResult(level: "S", held: h))
            XCTAssertEqual(f.text, "Изпратено, чака одобрение в терминала")
            XCTAssertEqual(f.tone, .orange)
            XCTAssertEqual(f.symbol, "exclamationmark.triangle")
            XCTAssertEqual(f.lifetime, 10)
        }
        let u = RowFeedback.from(result: ActionResult(level: "S", held: "unknown"))
        XCTAssertEqual(u.text, "Изпратено; може да чака одобрение")
        XCTAssertEqual(u.tone, .orange)
    }

    func testSuccessLifetimeAndClearOnClose() {
        let f = RowFeedback.from(result: ActionResult(level: "T"))
        XCTAssertEqual(f.lifetime, 4)
        XCTAssertTrue(f.clearsOnClose)
        let e = RowFeedback.error("x")
        XCTAssertNil(e.lifetime)
        XCTAssertFalse(e.clearsOnClose)
    }

    func testReasonLine() {
        let w = RowFeedback.from(result: ActionResult(level: "S", held: "no", reason: "session-waiting"))
        XCTAssertEqual(w.detail, "Сесията чака отговор в терминала")
        let other = RowFeedback.from(result: ActionResult(level: "C", reason: "mode-none"))
        XCTAssertEqual(other.detail, "mode-none")
        XCTAssertNil(RowFeedback.from(result: ActionResult(level: "T")).detail)
    }

    func testPartialUpload() {
        let r = ActionResult(level: "C", reason: "upload-failed", uploaded: [RecvResult(path: "/a", size: 1, sha256: "x")],
                             failed: [FailedUpload(path: "/b", error: "ssh: Connection timed out")])
        let f = RowFeedback.from(result: r)
        XCTAssertEqual(f.text, "Качени 1 от 2. Грешка: Връзката изтече")
        XCTAssertEqual(f.tone, .red)
    }

    func testErrorReasons() {
        let no = SessionDropError.helper(code: 3, message: "deliver: no session s_1", exitStatus: 3, deliver: nil)
        XCTAssertEqual(RowFeedback.from(error: no).text, "Грешка: Сесията вече я няма")
        XCTAssertTrue(RowFeedback.from(error: no).canRetry)
        XCTAssertEqual(ErrorReason.describe(SessionDropError.helper(code: 4, message: "", exitStatus: 4, deliver: nil)), "Доставката е недостъпна")
        XCTAssertEqual(ErrorReason.describe(SessionDropError.helper(code: 5, message: "", exitStatus: 5, deliver: nil)), "Грешка при запис на машината")
        XCTAssertEqual(ErrorReason.describe(SessionDropError.connection("ssh: connect to host x port 22: Connection timed out")), "Връзката изтече")
        XCTAssertEqual(ErrorReason.describe(SessionDropError.connection("buildmac: Permission denied (publickey).")), "Отказан достъп (ключ)")
        XCTAssertEqual(ErrorReason.describe(SessionDropError.connection("ssh: Could not resolve hostname nope")), "Хостът не е намерен")
        let long = SessionDropError.local(String(repeating: "x", count: 300))
        XCTAssertEqual(ErrorReason.describe(long).count, 120)
        XCTAssertEqual(ErrorReason.translate("first\nsecond"), "first")
    }

    func testFolderAndEmptyClipboardAreNotRetryable() {
        XCTAssertEqual(RowFeedback.from(error: SessionDropError.folderNotSupported("/x")).text, "Папки не се поддържат")
        XCTAssertFalse(RowFeedback.folder.canRetry)
        XCTAssertEqual(RowFeedback.from(error: SessionDropError.nothingToSend).text, "Clipboard-ът е празен")
    }

    func testUploadProgressTexts() {
        XCTAssertEqual(RowFeedback.uploading(name: "a.png", index: 2, total: 5, fraction: 0.42).text,
                       "Качване 2 от 5: a.png, 42 %")
        XCTAssertEqual(RowFeedback.uploading(name: "a.png", index: 1, total: 1, fraction: 0.5).text, "Качване: a.png, 50 %")
        XCTAssertEqual(RowFeedback.uploadingSmall.text, "Качване…")
        XCTAssertTrue(RowFeedback.uploadingSmall.busy)
        XCTAssertEqual(RowFeedback.delivering.text, "Доставка…")
    }

    // design §4: ages

    func testLastUpdatedText() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AgeText.lastUpdated(now.addingTimeInterval(-20), now: now), "последно обновено преди по-малко от минута")
        XCTAssertEqual(AgeText.lastUpdated(now.addingTimeInterval(-3 * 60), now: now), "последно обновено преди 3 мин")
        XCTAssertEqual(AgeText.lastUpdated(now.addingTimeInterval(-59 * 60), now: now), "последно обновено преди 59 мин")
        XCTAssertEqual(AgeText.lastUpdated(now.addingTimeInterval(-2 * 3600), now: now), "последно обновено преди 2 ч")
        XCTAssertEqual(AgeText.lastUpdated(now.addingTimeInterval(-3 * 86400), now: now), "последно обновено преди 3 дни")
    }

    func testSizeText() {
        XCTAssertEqual(SizeText.format(412_000), "412 KB")
        XCTAssertEqual(SizeText.format(240_000_000), "240 MB")
        XCTAssertEqual(SizeText.format(20), "20 B")
    }

    /// v0.1.2: only a result that reached the session lets a drag-opened popover close by itself.
    func testOnlyPastedOrSentUnheldCountsAsDelivered() {
        XCTAssertTrue(RowFeedback.from(result: ActionResult(level: "T")).delivered)
        XCTAssertTrue(RowFeedback.from(result: ActionResult(level: "S", held: "no")).delivered)
        XCTAssertTrue(RowFeedback.from(result: ActionResult(level: "S")).delivered)
        for h in ["yes", "expected", "unknown"] {
            XCTAssertFalse(RowFeedback.from(result: ActionResult(level: "S", held: h)).delivered, h)
        }
        XCTAssertFalse(RowFeedback.from(result: ActionResult(level: "C")).delivered)
        XCTAssertFalse(RowFeedback.from(result: ActionResult(level: "C", deliverError: "deliver: no session")).delivered)
        XCTAssertFalse(RowFeedback.error("x").delivered)
        XCTAssertFalse(RowFeedback.folder.delivered)
        XCTAssertFalse(RowFeedback.uploadingSmall.delivered)
    }
}
