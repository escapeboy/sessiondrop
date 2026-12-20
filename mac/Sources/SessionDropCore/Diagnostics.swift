import Foundation

/// Plain-text report for a bug report ("Copy diagnostics" in Settings). Holds versions, settings and
/// per-machine state; no session titles, folders, messages or file names.
public enum Diagnostics {
    public static func report(appVersion: String, build: String, os: String, language: UILanguage,
                              dropAction: DeliverAction, updaterOn: Bool, machines: [MachineState]) -> String {
        var lines = [
            "SessionDrop \(appVersion) (\(build))",
            "macOS: \(os)",
            "UI language: \(language == .bg ? "bg" : "en")",
            "drop action: \(dropAction.rawValue)",
            "automatic update checks: \(updaterOn ? "on" : "off")",
            "machines: \(machines.count)",
        ]
        for m in machines {
            let versions = Set(m.sessions.map(\.ccVersion).filter { !$0.isEmpty }).sorted()
            var line = "- \(m.name): \(describe(m.status)), \(m.sessions.count) session(s)"
            if !versions.isEmpty { line += ", Claude Code \(versions.joined(separator: ", "))" }
            lines.append(line)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func describe(_ s: MachineStatus) -> String {
        switch s {
        case .connecting: return "connecting"
        case .connected: return "connected"
        case .offline(let reason): return "offline (\(reason))"
        case .noHelper: return "no helper"
        case .helperOld(let v): return "old helper \(v)"
        case .installing: return "installing"
        case .setupQuestion: return "setup question"
        }
    }
}
