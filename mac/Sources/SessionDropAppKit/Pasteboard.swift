import AppKit
import SessionDropCore

/// Reading files, images and text from an NSPasteboard: the clipboard ("Постави", spec 3.4) and
/// the drag pasteboard (status item and rows, design §6).
/// https://developer.apple.com/documentation/appkit/nspasteboard
public enum PasteboardReader {
    /// Types registered on every drag destination (design §6).
    public static let dragTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .string]

    public static func fileURLs(from pb: NSPasteboard) -> [URL] {
        let objs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return objs ?? []
    }

    /// PNG bytes of the image on the pasteboard; TIFF and other bitmap types are converted.
    public static func imagePNG(from pb: NSPasteboard) -> Data? {
        if let d = pb.data(forType: .png) { return d }
        if let d = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: d) {
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    public static func text(from pb: NSPasteboard) -> String? {
        guard let s = pb.string(forType: .string), !s.isEmpty else { return nil }
        return s
    }

    /// Files first, then an image, then text (plan "Actions").
    public static func content(from pb: NSPasteboard) -> ClipboardContent {
        let f = fileURLs(from: pb)
        if !f.isEmpty { return .files(f) }
        if let png = imagePNG(from: pb) { return .image(png) }
        if let t = text(from: pb) { return .text(t) }
        return .empty
    }

    /// Items of a drag. When files are present only they are returned (Finder adds icon images
    /// and names to the pasteboard that are not content).
    public static func dropItems(from pb: NSPasteboard) -> [DropItem] {
        switch content(from: pb) {
        case .empty: return []
        case let .files(u): return u.map { .fileURL($0) }
        case let .image(d): return [.image(d)]
        case let .text(t): return [.text(t)]
        }
    }

    /// Files, images and text are accepted; anything else is refused (the cursor shows no copy).
    public static func canAccept(_ pb: NSPasteboard) -> Bool {
        if case .empty = content(from: pb) { return false }
        return true
    }
}

/// The Mac clipboard behind `Clipboard` (criterion 2.5, 3.4).
public final class PasteboardClipboard: Clipboard, @unchecked Sendable {
    private let pasteboard: NSPasteboard

    public init(_ pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    public func read() throws -> ClipboardContent { PasteboardReader.content(from: pasteboard) }

    /// Remote paths are text, not local file URLs.
    public func writeText(_ text: String) throws {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            throw SessionDropError.local("clipboard: cannot write")
        }
    }
}
