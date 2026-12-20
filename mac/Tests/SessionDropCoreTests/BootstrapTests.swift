import Foundation
import XCTest
@testable import SessionDropCore

final class BootstrapTests: SessionDropTestCase {
    func testVersionOrder() {
        XCTAssertFalse(HelperVersionOrder.needsUpdate(remote: "0.2.0", bundled: "0.2.0"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "0.1.0", bundled: "0.2.0"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "v0.1.9", bundled: "v0.1.10"))
        XCTAssertFalse(HelperVersionOrder.needsUpdate(remote: "0.3.0", bundled: "0.2.0")) // newer stays
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "0.2.0-rc1", bundled: "0.2.0"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "0.2.0-rc2", bundled: "0.2.0-rc10"))
        XCTAssertFalse(HelperVersionOrder.needsUpdate(remote: "0.2.0-rc10", bundled: "0.2.0-rc2"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "0.2.0-beta.2", bundled: "0.2.0-rc.1"))
        XCTAssertFalse(HelperVersionOrder.needsUpdate(remote: "0.2.0", bundled: "0.2.0-rc1"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "dev", bundled: "0.2.0"))
        XCTAssertTrue(HelperVersionOrder.needsUpdate(remote: "0.2.0", bundled: "dev"))
        XCTAssertFalse(HelperVersionOrder.needsUpdate(remote: "dev", bundled: "dev"))
    }

    func testPlatform() {
        XCTAssertEqual(Bootstrapper.platform(uname: "Linux x86_64\n"), "linux-amd64")
        XCTAssertEqual(Bootstrapper.platform(uname: "Linux aarch64"), "linux-arm64")
        XCTAssertEqual(Bootstrapper.platform(uname: "Darwin arm64"), "darwin-arm64")
        XCTAssertNil(Bootstrapper.platform(uname: "Darwin x86_64"))
        XCTAssertNil(Bootstrapper.platform(uname: "FreeBSD amd64"))
        XCTAssertNil(Bootstrapper.platform(uname: ""))
    }

    /// A fake helper: a shell script whose `version` prints `v`.
    func fakeHelper(_ v: String) -> String {
        "#!/bin/sh\nif [ \"$1\" = version ]; then echo '{\"adapter\":\"x\",\"helper\":\"\(v)\",\"protocol\":1,\"v\":1}'; else exit 2; fi\n"
    }

    func makeBundle(version: String) throws -> HelperBundle {
        let d = try tempDir("bundle")
        for p in ["linux-amd64", "linux-arm64", "darwin-arm64"] {
            let f = d.appendingPathComponent("sessiondrop-\(p)")
            try fakeHelper(version).write(to: f, atomically: true, encoding: .utf8)
        }
        return HelperBundle(directory: d, version: version)
    }

    /// Missing → installed; older → replaced; same → current. Runs the real upload command line
    /// through the local shell, with a path that has a space in it.
    func testMissingOlderCurrent() async throws {
        let remote = try tempDir("remote")
        let path = remote.appendingPathComponent("bin dir/sessiondrop").path
        let loc = HelperLocation(path: path)
        let b = Bootstrapper(transport: LocalShellTransport(), location: loc, bundle: try makeBundle(version: "0.2.0"))

        let r1 = try await b.ensure()
        XCTAssertEqual(r1.action, "installed")
        XCTAssertNil(r1.previous)
        XCTAssertEqual(r1.version, "0.2.0")
        XCTAssertNotNil(r1.platform)
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o755)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".tmp"))

        let r2 = try await b.ensure()
        XCTAssertEqual(r2.action, "current")

        try fakeHelper("0.1.0").write(toFile: path, atomically: true, encoding: .utf8)
        let r3 = try await b.ensure()
        XCTAssertEqual(r3.action, "replaced")
        XCTAssertEqual(r3.previous, "0.1.0")
        XCTAssertEqual(r3.version, "0.2.0")

        try "#!/bin/sh\necho garbage\n".write(toFile: path, atomically: true, encoding: .utf8)
        let r4 = try await b.ensure()
        XCTAssertEqual(r4.action, "replaced")
        XCTAssertEqual(r4.version, "0.2.0")
    }

    func testUploadedBinaryMustReportBundledVersion() async throws {
        let remote = try tempDir("remote")
        let bundle = try makeBundle(version: "0.2.0")
        for p in ["linux-amd64", "linux-arm64", "darwin-arm64"] { // binaries say 0.1.5, bundle says 0.2.0
            try fakeHelper("0.1.5").write(to: bundle.binary(for: p), atomically: true, encoding: .utf8)
        }
        let b = Bootstrapper(transport: LocalShellTransport(), location: HelperLocation(path: remote.path + "/sessiondrop"),
                             bundle: bundle)
        do {
            _ = try await b.ensure()
            XCTFail("expected bootstrap error")
        } catch let SessionDropError.bootstrap(m) {
            XCTAssertTrue(m.contains("0.1.5"), m)
        }
    }
}
