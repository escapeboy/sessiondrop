import Foundation
import XCTest
@testable import SessionDropCore

final class PrivateTempTests: SessionDropTestCase {
    func mode(_ path: String) throws -> Int {
        try (FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber).intValue
    }

    func testDirectoryIs0700AndUnpredictable() throws {
        let parent = try tempDir("pt")
        let a = try PrivateTemp.makeDirectory(in: parent, prefix: "sessiondrop-")
        let b = try PrivateTemp.makeDirectory(in: parent, prefix: "sessiondrop-")
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.lastPathComponent.hasPrefix("sessiondrop-"))
        XCTAssertEqual(a.lastPathComponent.count, "sessiondrop-".count + 8)
        XCTAssertEqual(try mode(a.path), 0o700)
    }

    /// Paths someone else prepared (a directory with a guessable name, a planted file, a
    /// symlink) are never reused or followed.
    func testPreexistingPathsAreNotReused() throws {
        let parent = try tempDir("pt")
        let planted = parent.appendingPathComponent("sessiondrop-AAAAAAAA")
        try FileManager.default.createDirectory(at: planted, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o777])
        for _ in 0..<20 {
            XCTAssertNotEqual(try PrivateTemp.makeDirectory(in: parent, prefix: "sessiondrop-").path, planted.path)
        }
        let f = parent.appendingPathComponent("exists")
        try Data("theirs".utf8).write(to: f)
        XCTAssertThrowsError(try PrivateTemp.write(Data("mine".utf8), to: f))
        XCTAssertEqual(try String(contentsOf: f, encoding: .utf8), "theirs")
        let target = parent.appendingPathComponent("target")
        let link = parent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try PrivateTemp.write(Data("mine".utf8), to: link))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let ok = parent.appendingPathComponent("new")
        try PrivateTemp.write(Data("mine".utf8), to: ok)
        XCTAssertEqual(try mode(ok.path), 0o600)
    }

    /// A clipboard image is written in a private dir (0700, file 0600) that is gone afterwards.
    func testActionsScratchIsPrivateAndRemoved() async throws {
        let parent = try tempDir("scratch")
        let seen = Box<[String]>([])
        let t = ScriptedTransport { cmd, _, _ in
            if cmd == "recv" {
                return .ok(#"{"path":"/w/x.png","size":1,"sha256":"\#(SHA256.hex(Data([1])))","v":1}"#)
            }
            return .ok(#"{"level":"T","v":1}"#)
        }
        t.observe = { call in
            guard call.command == "recv" else { return }
            let fm = FileManager.default
            for d in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? [] {
                let p = parent.appendingPathComponent(d).path
                let dm = (try? fm.attributesOfItem(atPath: p)[.posixPermissions] as? NSNumber)?.intValue ?? 0
                let files = (try? fm.contentsOfDirectory(atPath: p)) ?? []
                let fmode = files.first.flatMap {
                    (try? fm.attributesOfItem(atPath: p + "/" + $0)[.posixPermissions] as? NSNumber)?.intValue
                } ?? 0
                seen.value.append("\(d.prefix(6)) \(String(dm, radix: 8)) \(String(fmode, radix: 8))")
            }
        }
        let a = Actions(helper: HelperClient(transport: t), clipboard: FakeClipboard(.image(Data([1]))),
                        scratchDir: parent)
        _ = try await a.paste(session: "s_1")
        XCTAssertEqual(seen.value, ["sessio 700 600"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parent.path), [])
    }
}
