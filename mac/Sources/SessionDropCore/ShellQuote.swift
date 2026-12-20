import Foundation

/// Quoting for the remote shell. ssh joins its arguments with spaces and hands the line to the
/// user's login shell (sh, bash or zsh), so every argument is wrapped in single quotes.
public enum ShellQuote {
    /// POSIX single-quoting: `it's` → `'it'\''s'`. Safe for any byte sequence except NUL.
    public static func quote(_ s: String) -> String {
        if !s.isEmpty, s.unicodeScalars.allSatisfy({ safe.contains($0) }) {
            return s
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A remote path that may start with `~` or `~/`: the tilde becomes `"$HOME"`, the rest is quoted.
    public static func path(_ p: String) -> String {
        if p == "~" { return "\"$HOME\"" }
        if p.hasPrefix("~/") {
            let rest = String(p.dropFirst(2))
            return rest.isEmpty ? "\"$HOME\"/" : "\"$HOME\"/" + quote(rest)
        }
        return quote(p)
    }

    public static func join(_ args: [String]) -> String {
        args.map(quote).joined(separator: " ")
    }

    private static let safe: Set<Unicode.Scalar> = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.,/:@+".unicodeScalars)
}
