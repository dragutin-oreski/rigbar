import RigCore
import SwiftUI

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let pressure = model.snapshot?.memory.pressure ?? .unknown
        HStack(spacing: 3) {
            Image(systemName: pressure == .normal || pressure == .unknown ? "memorychip" : "memorychip.fill")
            if pressure == .warn || pressure == .critical {
                Text((pressure == .critical ? "!!" : "!") + (model.snapshot?.memory.swapUsed.map { " " + Format.bytes($0) } ?? ""))
            }
        }
        .accessibilityLabel("RigBar, memory pressure \(pressure.rawValue)")
    }
}

struct PanelView: View {
    @ObservedObject var model: AppModel
    /// ImageRenderer draws neither ScrollView content nor menus: snapshots use a plain stack.
    var staticLayout = false
    @AppStorage("sortOrder") private var sortRaw = GroupSort.memory.rawValue
    static let width: CGFloat = 460
    static let height: CGFloat = 640

    private var order: GroupSort { GroupSort(rawValue: sortRaw) ?? .memory }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let snap = model.snapshot {
                Header(memory: snap.memory)
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 6)
                SortBar(selection: $sortRaw)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                Divider()
                scrolling {
                    VStack(alignment: .leading, spacing: 14) {
                        Section(title: "Development resources", empty: snap.resources.isEmpty ? "None running" : nil) {
                            ForEach(order.sorted(snap.resources, activity: model.activity, now: snap.time)) { g in
                                ResourceRow(group: g, now: snap.time, model: model, staticLayout: staticLayout)
                            }
                        }
                        Section(title: "Agent sessions (with what they run)", empty: snap.sessions.isEmpty ? "None" : nil) {
                            ForEach(order.sorted(snap.sessions, activity: model.activity, now: snap.time)) { g in
                                SessionRow(group: g, now: snap.time, copy: model.copy)
                            }
                        }
                        Section(title: "Big apps and other processes", empty: nil) {
                            let biggest = Array((snap.apps + snap.other).sorted { $0.footprint > $1.footprint }.prefix(8))
                            ForEach(order.sorted(biggest, activity: model.activity, now: snap.time)) { g in
                                SimpleRow(group: g, now: snap.time, model: model, staticLayout: staticLayout)
                            }
                        }
                        ForEach(snap.notes, id: \.self) { note in
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                }
                Divider()
                Footer(model: model, time: snap.time, staticLayout: staticLayout)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            } else {
                Text("Reading processes…").padding(20)
                Spacer()
            }
        }
        .frame(width: Self.width, height: Self.height, alignment: .topLeading)
    }

    @ViewBuilder
    private func scrolling<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if staticLayout {
            content().frame(maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { content() }
        }
    }
}

private struct Header: View {
    let memory: MemoryStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Circle().fill(color).frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text("Memory \(Format.bytes(memory.used)) of \(Format.bytes(memory.physical))")
                    .font(.headline)
                Text("Swap \(Format.bytes(memory.swapUsed)) · compressed \(Format.bytes(memory.compressed)) · pressure \(memory.pressure.rawValue)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var color: Color {
        switch memory.pressure {
        case .normal: return .green
        case .warn: return .orange
        case .critical: return .red
        case .unknown: return .gray
        }
    }
}

/// "Sort by  Memory | Running time | Idle time", plain buttons so snapshots render them too.
private struct SortBar: View {
    @Binding var selection: String

    var body: some View {
        HStack(spacing: 6) {
            Text("Sort by").font(.caption).foregroundStyle(.secondary)
            ForEach(GroupSort.allCases, id: \.self) { order in
                let selected = order.rawValue == selection
                Button { selection = order.rawValue } label: {
                    Text(order.label)
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(selected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .help("Idle time: how long since it last used the processor noticeably, as far as RigBar has seen. "
              + "\"+\" means at least that long: RigBar has not seen it busy since RigBar started.")
    }
}

private struct Section<Content: View>: View {
    let title: String
    let empty: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let empty { Text(empty).font(.callout).foregroundStyle(.secondary) }
            content
        }
    }
}

/// Size on the right, title and detail on the left, a second line below.
private struct RowFrame<Second: View>: View {
    let title: String
    let detail: String?
    let size: UInt64
    let unmeasured: Int
    @ViewBuilder var second: Second

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.callout.weight(.medium)).lineLimit(1)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 8)
                Text(Format.bytes(size) + (unmeasured > 0 ? "+" : ""))
                    .font(.callout.monospacedDigit())
            }
            second
        }
    }
}

/// The second line of a row, with "Stop…" on the right. Stopping always takes two clicks: the
/// first shows what will happen, the second does it.
private struct ActionLine: View {
    let text: String
    let color: Color
    let group: RigCore.Group
    @ObservedObject var model: AppModel
    let staticLayout: Bool
    @State private var confirming = false

    var body: some View {
        let action = model.stopPlan(for: group)
        let state = model.stopState(for: group)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(text).font(.caption).foregroundStyle(color).lineLimit(2)
                Spacer(minLength: 6)
                if action != nil {
                    switch state {
                    case .stopping:
                        Text("Stopping…").font(.caption).foregroundStyle(.secondary)
                    case .idle, .stillRunning:
                        if staticLayout {
                            Text("Stop…").font(.caption).foregroundStyle(Color.accentColor)
                        } else if !confirming {
                            Button(state == .stillRunning ? "Still running: force…" : "Stop…") {
                                confirming = state == .stillRunning || model.beginStop(group)
                            }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                    }
                }
            }
            if confirming, let action {
                let force = state == .stillRunning
                VStack(alignment: .leading, spacing: 4) {
                    Text((force ? "It did not stop when asked. " : "") + StopPlanner.warning(for: group, action: action, force: force))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(force ? "Force stop" : "Stop, free \(Format.bytes(group.footprint))", role: .destructive) {
                            confirming = false
                            model.stop(group, force: force)
                        }
                        Button("Cancel") { confirming = false; model.cancelStop(group) }
                    }
                    .controlSize(.small)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.12)))
            }
        }
    }
}

private struct ResourceRow: View {
    let group: RigCore.Group
    let now: Date
    @ObservedObject var model: AppModel
    let staticLayout: Bool

    var body: some View {
        RowFrame(title: group.title, detail: group.detail, size: group.footprint, unmeasured: group.unmeasured) {
            ActionLine(text: line, color: nobodyActive || group.unused ? .orange : .secondary, group: group, model: model,
                       staticLayout: staticLayout)
            if let hint = group.hint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(group.unused ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var line: String {
        var parts = ["running \(Format.duration(now.timeIntervalSince(group.started)))"]
        if let idle = Format.activityText(model.activity.activity(of: group, now: now), now: now) { parts.append(idle) }
        parts.append(Format.ownerLine(group.owner, now: now, sharedService: shared))
        return parts.joined(separator: " · ")
    }

    var shared: Bool { group.resourceKind?.isHostService == true }

    /// Nobody known, the owner ended, or the owner waits for you: the rows later steps would act on.
    /// Shared services never are (later steps only notify about them).
    var nobodyActive: Bool {
        guard !shared else { return false }
        guard let o = group.owner else { return true }
        return o.state == .gone || o.state == .waitingForYou
    }
}

private struct SessionRow: View {
    let group: RigCore.Group
    let now: Date
    let copy: (String) -> Void

    var body: some View {
        RowFrame(title: group.title, detail: group.detail, size: group.footprint, unmeasured: group.unmeasured) {
            HStack(spacing: 6) {
                if let info = group.session {
                    Text(Format.stateLine(info, now: now))
                        .font(.caption)
                        .foregroundStyle(info.state == .waitingForYou ? Color.orange : Color.secondary)
                    if let resume = info.resumeCommand, info.state == .waitingForYou {
                        Button("Copy resume command") { copy(resume) }
                            .buttonStyle(.link)
                            .font(.caption)
                            .help(resume)
                    }
                }
            }
        }
    }
}

private struct SimpleRow: View {
    let group: RigCore.Group
    let now: Date
    @ObservedObject var model: AppModel
    let staticLayout: Bool

    var body: some View {
        RowFrame(title: group.title, detail: group.detail, size: group.footprint, unmeasured: group.unmeasured) {
            ActionLine(text: line, color: .secondary, group: group, model: model, staticLayout: staticLayout)
        }
    }

    var line: String {
        var parts = ["running \(Format.duration(now.timeIntervalSince(group.started)))"]
        if let idle = Format.activityText(model.activity.activity(of: group, now: now), now: now) { parts.append(idle) }
        return parts.joined(separator: " · ")
    }
}

private struct Footer: View {
    @ObservedObject var model: AppModel
    let time: Date
    var staticLayout = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error = model.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Text("Updated \(time.formatted(date: .omitted, time: .standard)) · stops only what you click")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if staticLayout {
                    Text("More").font(.caption)
                } else {
                Menu("More") {
                    Button("Open Activity Monitor") { model.openActivityMonitor() }
                    Button("Open sample log folder") { model.openSamplesFolder() }
                    Divider()
                    Button("Quit RigBar") { NSApplication.shared.terminate(nil) }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                }
            }
        }
    }
}
