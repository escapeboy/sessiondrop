import Foundation

// What was dropped or is waiting for a session (design §6).

/// One item taken from a drag pasteboard by the app.
public enum DropItem: Sendable, Equatable {
    case fileURL(URL)
    /// Image data (PNG or TIFF); the app converts it to PNG before it is sent.
    case image(Data)
    case text(String)
}

public enum PendingContent: Sendable, Equatable {
    case files([URL])
    case image(Data)
    case text(String)

    /// The bar above the groups: "3 файла: избери сесия" (design §6).
    public var barText: String {
        switch self {
        case let .files(u): return tr("\(u.count == 1 ? "1 файл" : "\(u.count) файла"): избери сесия",
                                   "\(u.count == 1 ? "1 file" : "\(u.count) files"): choose a session")
        case .image: return tr("1 изображение: избери сесия", "1 image: choose a session")
        case .text: return tr("Текст: избери сесия", "Text: choose a session")
        }
    }

    public var clipboardContent: ClipboardContent {
        switch self {
        case let .files(u): return .files(u)
        case let .image(d): return .image(d)
        case let .text(t): return .text(t)
        }
    }
}

public enum DropRejection: Error, Equatable, Sendable {
    case folder
    case mixed
    case empty

    public var feedback: RowFeedback {
        switch self {
        case .folder: return .folder
        case .mixed: return .mixed
        case .empty: return .clipboardEmpty
        }
    }
}

public enum DropClassifier {
    /// Files (all of them, no folder), or one image, or text. A folder rejects the whole drop;
    /// files together with text (or an image) are "mixed" (design §6 table).
    public static func classify(_ items: [DropItem], isDirectory: (URL) -> Bool = DropClassifier.fileIsDirectory)
        -> Result<PendingContent, DropRejection> {
        var files: [URL] = []
        var images: [Data] = []
        var texts: [String] = []
        for i in items {
            switch i {
            case let .fileURL(u): files.append(u)
            case let .image(d): images.append(d)
            case let .text(t): texts.append(t)
            }
        }
        if !files.isEmpty {
            if files.contains(where: isDirectory) { return .failure(.folder) }
            if !images.isEmpty || !texts.isEmpty { return .failure(.mixed) }
            return .success(.files(files))
        }
        if let img = images.first {
            if !texts.isEmpty { return .failure(.mixed) }
            return .success(.image(img))
        }
        let text = texts.joined(separator: "\n")
        if text.isEmpty { return .failure(.empty) }
        return .success(.text(text))
    }

    public static func fileIsDirectory(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }
}

/// A clipboard that reads the pending content and writes to the real one: `Actions` then treat a
/// drop on the icon, kept until the owner picks a session, like a paste.
public final class PendingClipboard: Clipboard, @unchecked Sendable {
    private let content: ClipboardContent
    private let real: any Clipboard

    public init(content: ClipboardContent, real: any Clipboard) {
        self.content = content
        self.real = real
    }

    public func read() throws -> ClipboardContent { content }
    public func writeText(_ text: String) throws { try real.writeText(text) }
}
