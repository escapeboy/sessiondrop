import Foundation

/// What the clipboard holds, in the order the app checks it (plan "Actions": files, image, text).
public enum ClipboardContent: Sendable, Equatable {
    case empty
    case files([URL])
    /// PNG bytes (the macOS implementation converts TIFF and other image types to PNG).
    case image(Data)
    case text(String)
}

/// The Mac clipboard behind a protocol (criterion 2.5). The `NSPasteboard` implementation is
/// part of the macOS app (phase 3); Linux and the unit tests use `FakeClipboard`.
public protocol Clipboard: Sendable {
    func read() throws -> ClipboardContent
    /// Replaces the clipboard with plain text (remote paths are text, not local file URLs).
    func writeText(_ text: String) throws
}

public final class FakeClipboard: Clipboard, @unchecked Sendable {
    private let lock = NSLock()
    private var content: ClipboardContent
    private var _writes: [String] = []

    public init(_ content: ClipboardContent = .empty) {
        self.content = content
    }

    public func read() throws -> ClipboardContent {
        lock.withLock { content }
    }

    public func writeText(_ text: String) throws {
        lock.withLock {
            content = .text(text)
            _writes.append(text)
        }
    }

    public func set(_ c: ClipboardContent) {
        lock.withLock { content = c }
    }

    /// Every `writeText` call, oldest first.
    public var writes: [String] {
        lock.withLock { _writes }
    }
}
