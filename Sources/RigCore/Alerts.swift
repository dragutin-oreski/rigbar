import Foundation

/// When to warn about memory. Driven by the kernel's own pressure level, not by swap occupancy
/// (swap files are added and removed as needed, so "percent of swap" is not a fill level):
/// critical warns at once, warn after it has lasted a minute; after a warning, quiet until the
/// pressure has been normal for five minutes, then at most once an hour.
public struct MemoryAlertPolicy: Sendable {
    public var warnSustain: TimeInterval = 60
    public var calmBeforeRearm: TimeInterval = 5 * 60
    public var minimumGap: TimeInterval = 3600

    private var warnSince: Date?
    private var normalSince: Date?
    private var lastAlert: Date?
    private var armed = true

    public init() {}

    /// Feed every sample; returns true when a notification should go out now.
    public mutating func update(pressure: MemoryPressure, now: Date) -> Bool {
        switch pressure {
        case .unknown:
            // No reading is not a calm reading: it neither re-arms nor warns.
            normalSince = nil
            return false
        case .normal:
            warnSince = nil
            if normalSince == nil { normalSince = now }
            if let since = normalSince, now.timeIntervalSince(since) >= calmBeforeRearm { armed = true }
            return false
        case .warn, .critical:
            normalSince = nil
            if warnSince == nil { warnSince = now }
            let sustained = pressure == .critical || now.timeIntervalSince(warnSince ?? now) >= warnSustain
            let spaced = lastAlert.map { now.timeIntervalSince($0) >= minimumGap } ?? true
            guard sustained, armed, spaced else { return false }
            armed = false
            lastAlert = now
            return true
        }
    }

    /// "Memory is tight (critical), swap 18 GB" / "Biggest: iOS simulator 13 GB (no session known), …".
    /// The biggest groups of any kind, by memory; "Everything else" is not a thing one can close.
    public static func message(for snapshot: Snapshot, limit: Int = 3) -> (title: String, body: String) {
        let m = snapshot.memory
        let title = "Memory is tight (\(m.pressure.rawValue))" + (m.swapUsed.map { ", swap \(Format.bytes($0))" } ?? "")
        let picks = snapshot.allGroups.filter { $0.id != "proc:*" }.sorted { $0.footprint > $1.footprint }.prefix(limit)
        let body = picks.map { g -> String in
            var text = "\(g.title) \(Format.bytes(g.footprint))"
            if g.kind == .resource {
                if let o = g.owner {
                    text += o.state == .gone ? " (its session ended)" : " (\(o.state.label))"
                } else if g.resourceKind?.isHostService != true {
                    text += " (no session known)"
                }
            } else if g.kind == .session, let info = g.session {
                text += " (\(Format.stateLine(info, now: snapshot.time)))"
            }
            return text
        }.joined(separator: ", ")
        return (title, body.isEmpty ? "Open RigBar to see what uses it." : "Biggest: " + body)
    }
}
