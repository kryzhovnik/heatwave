import HeatwaveCore
import SwiftUI

/// The menu's steward section: its state and last good run, what each session uses,
/// open questions, and what waits for the user. Only while the steward is on.
struct StewardView: View {
    let model: AppModel

    private static let sessionCount = 4

    var body: some View {
        let state = model.steward
        VStack(alignment: .leading, spacing: 5) {
            header(state)
            if model.stewardExpanded { details(state) }
            if let problem = state.problem {
                note("Steward problem: \(problem)", color: Palette.color(for: .warning))
            }
            if model.notificationsDenied {
                note("Notifications are off for Heatwave in System Settings: the steward shows its messages only here", color: Palette.color(for: .warning))
            }
            ForEach(state.told, id: \.identifier) { told($0) }
            sessions(state)
            ForEach(state.questions, id: \.self) { row("Asked: \($0)", "no answer yet") }
            learning(state)
        }
        .padding(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
    }

    private func header(_ state: StewardState) -> some View {
        Button { model.stewardExpanded.toggle() } label: {
            HStack(spacing: 6) {
                Text("Steward" + (state.dryRun ? " (dry run)" : ""))
                    .font(.system(size: 12, weight: .semibold))
                Image(systemName: model.stewardExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                Spacer(minLength: 0)
                Text(Self.status(state))
                    .font(.system(size: 12))
                    .foregroundStyle(state.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Palette.color(for: .warning)))
                    .monospacedDigit()
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// "Idle · last good run 14:10".
    static func status(_ state: StewardState) -> String {
        let now = switch state.activity {
        case .off: "Off"
        case .starting: "Starting"
        case .idle: "Idle"
        case .thinking: "Thinking"
        case let .paused(until): "Paused until \(time(until))"
        case let .waiting(until): until == .distantFuture ? "Not running" : "Failed, next try \(time(until))"
        }
        return now + " · " + (state.lastGoodRun.map { "last good run \(time($0))" } ?? "no good run yet")
    }

    private static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month().day().hour().minute())
    }

    /// A message to the user, with the buttons of its notification.
    private func told(_ notice: StewardNotice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            note(notice.text, color: .primary)
            HStack(spacing: 8) {
                if let action = notice.action {
                    Button(action.buttonTitle) { model.perform(action) }.controlSize(.small).help(action.title)
                }
                button("Leave Alone", .leaveAlone(notice.decisionID), help: "The steward does not speak about it again")
            }
        }
    }

    @ViewBuilder private func sessions(_ state: StewardState) -> some View {
        if !state.uses.isEmpty {
            Text("Memory by Claude Code session")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            ForEach(state.uses.prefix(Self.sessionCount)) { use in
                VStack(alignment: .leading, spacing: 1) {
                    row(
                        use.name + (use.appWithoutTerminal.map { " · \($0)" } ?? ""),
                        (use.resources + [ByteText.size(use.memoryBytes)]).joined(separator: ", ")
                    )
                    if let directory = use.directory {
                        Text((directory as NSString).abbreviatingWithTildeInPath)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    @ViewBuilder private func learning(_ state: StewardState) -> some View {
        if state.canGeneralize, !state.isLearning {
            HStack(spacing: 8) {
                Text("\(state.newUseCases) use cases to learn from").font(.system(size: 13))
                Spacer(minLength: 0)
                button("Generalize", .generalize, help: "Make rules from the use cases; later this starts by itself")
            }
        }
        ForEach(state.pending) { rule in
            VStack(alignment: .leading, spacing: 4) {
                note("New scenario: \(rule.text)", color: .primary)
                HStack(spacing: 8) {
                    button("Accept", .accept(rule.id), help: "Use it if every test case still passes")
                    button("Refuse", .remove(rule.id), help: "Drop it; it is not proposed again")
                }
                .disabled(state.isLearning)
            }
        }
    }

    private func details(_ state: StewardState) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            row("Cost today", String(format: "$%.2f", state.costTodayUSD))
            row("Use cases", state.isLearning ? "Checking rules…" : "\(state.newUseCases) of \(state.useCasesNeeded)")
            if let text = state.tooFewCases { note(text, color: .secondary) }
            if let text = state.learningNote { note("Last learning: \(text)", color: .secondary) }
            ForEach(state.learned) { rule in
                removable(rule.text, button: "Roll Back", .remove(rule.id), help: "From use cases \(rule.cases.joined(separator: ", "))")
                    .disabled(state.isLearning)
            }
            ForEach(state.leftAlone) { rule in
                removable(rule.text, button: "Forget", .removeUserRule(rule.id), help: "Let the steward speak about it again")
            }
            HStack(alignment: .top, spacing: 8) {
                note("Mac is slow or hot, but the steward is silent?", color: .secondary)
                Spacer(minLength: 0)
                button("Report Missed Problem", .reportMiss, help: "Save this moment as a use case, so the steward learns to speak up")
            }
        }
        .padding(.leading, 8)
        .overlay(alignment: .leading) { Rectangle().fill(Palette.separator).frame(width: 2) }
        .padding(.bottom, 4)
    }

    private func removable(_ text: String, button title: String, _ command: AppModel.StewardCommand, help: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            note(text, color: .primary)
            Spacer(minLength: 0)
            button(title, command, help: help)
        }
    }

    private func button(_ title: String, _ command: AppModel.StewardCommand, help: String) -> some View {
        Button(title) { model.perform(command) }
            .controlSize(.small)
            .help(help)
    }

    private func note(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(color)
            .lineLimit(3)
            .fixedSize(horizontal: false, vertical: true)
            .help(text)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().lineLimit(1).layoutPriority(1)
        }
        .font(.system(size: 13))
    }
}
