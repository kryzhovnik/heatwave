import AppKit
import HeatwaveCore
import SwiftUI

/// The popover under the menu bar item, per `design/Popover.dc.html`: header, the
/// thermal / CPU / memory rows, one row per problem, the top processes, Quit.
/// Sizes in points are the mockup's pixels.
struct PopoverView: View {
    let model: AppModel
    let openConfig: () -> Void

    var body: some View {
        let state = model.state
        VStack(alignment: .leading, spacing: 0) {
            header(state)
            separator
            metrics(state)
            if !state.problems.isEmpty {
                separator
                problems(state.problems)
            }
            if model.steward.isOn {
                separator
                StewardView(model: model)
            }
            separator.padding(.vertical, 4)
            tops(state)
            separator.padding(.vertical, 4)
            footer(state)
        }
        .padding(EdgeInsets(top: 14, leading: 6, bottom: 8, trailing: 6))
        .frame(width: 360)
        // No background of its own: the popover's system material shows through, as
        // in the other menu bar apps, and the semantic styles stay readable on it.
        .foregroundStyle(.primary)
    }

    // MARK: - Header

    private func header(_ state: MonitorState) -> some View {
        let worst = state.problems.first
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(nsImage: HeatwaveGlyph.image(size: 24, color: nil))
                    .renderingMode(.template)
                    .foregroundStyle(Palette.color(for: state.level))
                    .accessibilityHidden(true)
                Text(worst?.heading ?? "All clear")
                    .font(.system(size: 17, weight: .bold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button(action: openConfig) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16))
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Open Config")
                .accessibilityLabel("Open Config")
            }
            Text(worst?.summary ?? "Nothing needs attention")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let error = state.configError {
                Text("Config error: \(error)")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.color(for: .warning))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(error)
            }
        }
        .padding(EdgeInsets(top: 0, leading: 12, bottom: 10, trailing: 12))
    }

    // MARK: - Thermal, CPU, memory

    private func metrics(_ state: MonitorState) -> some View {
        VStack(spacing: 8) {
            metric("thermometer.medium", label: "Thermal state") {
                Text(state.thermal.rawValue.capitalized)
                    .fontWeight(.semibold)
                    .foregroundStyle(Palette.color(for: state.thermal.level))
            }
            metric("cpu", label: "CPU") {
                Text(state.totalCPUPercent.map { Rules.percent($0 / Double(max(state.cpuCount, 1))) } ?? "–")
            }
            metric("memorychip", label: "Memory") {
                Text(Format.memory(state.memory))
            }
        }
        .font(.system(size: 14))
        .monospacedDigit()
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    }

    private func metric(_ symbol: String, label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .frame(width: 18, height: 18)
                .accessibilityLabel(label)
            Spacer(minLength: 0)
            value()
        }
    }

    // MARK: - Problems

    private func problems(_ problems: [Problem]) -> some View {
        VStack(spacing: 0) {
            ForEach(problems) { problem in
                ProblemRow(problem: problem) { model.perform($0) }
            }
        }
        .padding(EdgeInsets(top: 6, leading: 0, bottom: 4, trailing: 0))
    }

    // MARK: - Top CPU, Top Memory

    private func tops(_ state: MonitorState) -> some View {
        let window = model.topWindow
        let cpu = window.map { state.topCPU(minutes: $0) } ?? []
        return VStack(alignment: .leading, spacing: 10) {
            top("Top CPU", cpu.map { ($0.name, Rules.percent($0.percent)) }) {
                if let window, state.topWindows.count > 1 {
                    windowSwitcher(state.topWindows, selected: window)
                }
            }
            top("Top Memory", state.topMemory.map { ($0.name, Format.bytes($0.memoryBytes ?? 0)) }) {}
        }
        .padding(EdgeInsets(top: 4, leading: 12, bottom: 6, trailing: 12))
    }

    /// The `1m · 5m · 10m` switcher of Top CPU: a click shows that window's top at
    /// once (every window's top is in the state) and the menu stays open.
    private func windowSwitcher(_ windows: [Double], selected: Double) -> some View {
        Picker("Top CPU window", selection: Binding(get: { selected }, set: { model.selectTopWindow($0) })) {
            ForEach(windows, id: \.self) { minutes in
                Text(Config.Top.label(minutes: minutes)).tag(minutes)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(.mini)
        .fixedSize()
        .help("Minutes Top CPU averages over")
    }

    /// A title with an optional control at its right end, and its rows, a name and a
    /// value each.
    private func top(
        _ title: String, _ rows: [(name: String, value: String)], @ViewBuilder accessory: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                accessory()
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 8) {
                    Text(row.name)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(row.value)
                        .monospacedDigit()
                }
                .font(.system(size: 13))
            }
        }
    }

    // MARK: - Quit

    private func footer(_ state: MonitorState) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                MenuItemButton(title: "Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                Spacer(minLength: 0)
                Text("Heatwave" + (state.selfCPUPercent.map { " " + Format.selfPercent($0) } ?? ""))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 8)
                    .help("Heatwave's own CPU over the latest minute with this menu closed, percent of one core")
            }
            if let note = model.loginItemNote {
                Button(note, action: LoginItem.openSettings)
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .help("Open Login Items in System Settings")
            }
        }
        .padding(EdgeInsets(top: 4, leading: 4, bottom: 0, trailing: 4))
    }

    private var separator: some View {
        Rectangle()
            .fill(Palette.separator)
            .frame(height: 1)
            .padding(.horizontal, 12)
    }
}

/// One problem: colored dot, name, value, and a round (x) button whose tooltip names
/// the action. A problem without an action has no button.
private struct ProblemRow: View {
    let problem: Problem
    let perform: (Problem.Action) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Palette.color(for: problem.level))
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(problem.rowName)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let cpu = problem.culprit?.cpuPercent {
                Text(Rules.percent(cpu))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let action = problem.action {
                Button { perform(action) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.quaternary))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(action.title)
                .accessibilityLabel(action.title)
            }
        }
        .font(.system(size: 14))
        .frame(minHeight: 22)
        .padding(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 8))
    }
}

/// A plain menu-like row button that highlights under the pointer.
struct MenuItemButton: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(hovered ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

// MARK: - Text

extension Problem {
    /// The bold header for the worst problem: the part of the title before ": "
    /// ("Heavy process" from "Heavy process: esbuild"); "Heat" for the heat rule.
    var heading: String {
        kind == .heat ? "Heat" : titleParts.heading
    }

    /// The grey line under the header: who the problem is about ("PosterBoard on
    /// iPhone 18 Pro" for a simulator's crash loop).
    var summary: String {
        if kind == .heat { return detail }
        return device.map { "\(titleParts.subject) on \($0)" } ?? titleParts.subject
    }

    /// The name in the problem's row.
    var rowName: String {
        if kind == .heat { return culprit.map { "Heat · \($0.name)" } ?? "Heat" }
        return device.map { "\(titleParts.subject) · \($0)" } ?? titleParts.subject
    }

    /// The simulator a crash loop runs on.
    private var device: String? {
        guard case let .stop(.simulator(device)) = action else { return nil }
        return device.displayName
    }

    private var titleParts: (heading: String, subject: String) {
        guard let range = title.range(of: ": ") else { return (title, detail) }
        return (String(title[..<range.lowerBound]), String(title[range.upperBound...]))
    }
}

enum Format {
    private static let gibibyte = 1_073_741_824.0
    private static let mebibyte = 1_048_576.0

    /// "1.4 GB" from 1 GB up, "296 MB" below (binary units, as Activity Monitor).
    static func bytes(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if value >= gibibyte { return String(format: "%.1f GB", value / gibibyte) }
        return "\(Int((value / mebibyte).rounded())) MB"
    }

    /// "11.4 of 16 GB".
    static func memory(_ memory: MemoryTotals) -> String {
        let used = Double(memory.usedBytes) / gibibyte
        let total = Double(memory.totalBytes) / gibibyte
        return String(format: "%.1f of %.0f GB", used, total)
    }

    /// "0.3%": Heatwave's own CPU, one decimal.
    static func selfPercent(_ value: Double) -> String {
        String(format: "%.1f%%", value)
    }
}
