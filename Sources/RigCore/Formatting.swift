import Foundation

public enum Format {
    /// 1.6 GB, 420 MB, 12 KB. Decimal-free below 10 GB only when whole.
    public static func bytes(_ value: UInt64) -> String {
        let gb = Double(value) / 1_073_741_824
        if gb >= 1 { return gb >= 10 ? String(format: "%.0f GB", gb) : String(format: "%.1f GB", gb) }
        let mb = Double(value) / 1_048_576
        if mb >= 1 { return String(format: "%.0f MB", mb) }
        return String(format: "%.0f KB", Double(value) / 1024)
    }

    /// A reading the kernel refused: say so instead of showing a zero that looks measured.
    public static func bytes(_ value: UInt64?) -> String {
        value.map { bytes($0) } ?? "unavailable"
    }

    /// 45 s, 12 min, 3 h, 5 d.
    public static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(Int(s)) s" }
        if s < 3600 { return "\(Int(s / 60)) min" }
        if s < 48 * 3600 { return "\(Int(s / 3600)) h" }
        return "\(Int(s / 86400)) d"
    }

    /// Who started a resource. Machine-wide services (Docker Desktop, the simulator service) belong
    /// to no session by design, so "no session known" would wrongly suggest something was lost.
    public static func ownerLine(_ owner: Owner?, now: Date, sharedService: Bool = false) -> String {
        if sharedService { return "shared by every session" }
        guard let owner else { return "no session known to have started it" }
        var line = "started by \(owner.label)"
        if owner.viaCodex { line += " (through Codex)" }
        switch owner.state {
        case .gone:
            line += ", which has ended"
        case .unknown:
            break
        default:
            line += " — \(owner.state.label)"
            if let since = owner.stateSince { line += " for \(duration(now.timeIntervalSince(since)))" }
        }
        if owner.remembered { line += " [seen earlier]" }
        return line
    }

    public static func stateLine(_ info: SessionInfo, now: Date) -> String {
        var line = info.state.label
        if let since = info.stateSince { line += " for \(duration(now.timeIntervalSince(since)))" }
        return line
    }

    /// The plain-text report `rig-snapshot` prints.
    public static func report(_ s: Snapshot) -> String {
        let now = s.time
        var out: [String] = []
        let m = s.memory
        out.append("Memory: \(bytes(m.used)) used of \(bytes(m.physical)), \(bytes(m.compressed)) compressed, "
                   + "swap \(bytes(m.swapUsed)) used, pressure \(m.pressure.rawValue)")
        func line(_ g: Group) -> String {
            var text = "  \(bytes(g.footprint).padding(toLength: 8, withPad: " ", startingAt: 0)) \(g.title)"
            if let d = g.detail { text += " (\(d))" }
            text += ", running \(duration(now.timeIntervalSince(g.started)))"
            if let cpu = g.cpuPercent { text += String(format: ", CPU %.0f%%", cpu) }
            if g.unmeasured > 0 { text += ", \(g.unmeasured) unmeasured" }
            return text
        }
        out.append("")
        out.append("Development resources:")
        if s.resources.isEmpty { out.append("  none running") }
        for g in s.resources {
            out.append(line(g))
            out.append("           \(ownerLine(g.owner, now: now, sharedService: g.resourceKind?.isHostService == true))")
            if let hint = g.hint { out.append("           \(g.unused ? "! " : "")\(hint)") }
        }
        out.append("")
        out.append("Agent sessions (memory includes what they run):")
        if s.sessions.isEmpty { out.append("  none") }
        for g in s.sessions {
            out.append(line(g))
            if let info = g.session {
                out.append("           \(stateLine(info, now: now))")
                if let resume = info.resumeCommand { out.append("           resume: \(resume)") }
            }
        }
        out.append("")
        out.append("Apps:")
        for g in s.apps { out.append(line(g)) }
        out.append("")
        out.append("Other processes:")
        for g in s.other { out.append(line(g)) }
        if !s.notes.isEmpty {
            out.append("")
            out.append("Notes: " + s.notes.joined(separator: "; "))
        }
        return out.joined(separator: "\n")
    }
}
