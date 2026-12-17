import AppKit
import ArchiveCore
import SwiftUI

struct PopoverView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let error = model.startupError {
                NoteLine(symbol: "exclamationmark.triangle.fill", text: error, tint: .orange)
            }
            if !model.settings.setupDone {
                VStack(alignment: .leading, spacing: 10) {
                    Text("DewPoint isn't set up yet.").foregroundStyle(.secondary)
                    Button("Set Up…") { open("setup") }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(spacing: 10) {
                        ForEach(model.settings.destinations) { destination in
                            DestinationRow(model: model, destination: destination, now: DemoMode.now ?? context.date) {
                                model.showProblems(for: destination.id)
                                open("problems")
                            }
                        }
                    }
                }
                if model.fullQueued {
                    Text("Check Everything starts when this run ends.").font(.caption).foregroundStyle(.secondary)
                }
            }
            footer
        }
        .padding(16)
        .frame(width: 380)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 26, height: 26)
            Text("DewPoint").font(.system(size: 15, weight: .semibold))
            Spacer()
            if model.settings.setupDone {
                StatePill(state: model.overallState)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if model.settings.setupDone {
                Button { model.backUpNow() } label: {
                    Label(model.isRunning ? "Backing Up…" : "Back Up Now", systemImage: "arrow.clockwise")
                }
                .disabled(model.isRunning)
                Button { model.checkEverything() } label: {
                    Label("Check Everything", systemImage: "checkmark.shield")
                }
                .help("Also checks that every copied file is still at each destination.")
            }
            #if DEBUG
            if !DemoMode.isOn {
                Button("Run Now") { model.runNowForTesting() }
                Button("Log") { NSWorkspace.shared.open(model.log.url) }
            }
            #endif
            Spacer()
            Button { open("settings") } label: { Image(systemName: "gearshape") }
                .help("Settings")
                .keyboardShortcut(",")
            Button { NSApplication.shared.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit DewPoint")
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .controlSize(.regular)
        .padding(.top, 2)
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate()
    }
}

/// The whole app's state in a word, coloured.
struct StatePill: View {
    let state: OverallState

    var body: some View {
        Label(word, systemImage: symbol)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var word: String {
        switch state {
        case .notSetUp: return "Not set up"
        case .caughtUp: return "All copied"
        case .copying: return "Copying"
        case .waiting: return "Waiting"
        case .needsAttention: return "Needs a look"
        }
    }

    private var symbol: String {
        switch state {
        case .notSetUp: return "drop"
        case .caughtUp: return "checkmark.circle.fill"
        case .copying: return "arrow.triangle.2.circlepath"
        case .waiting: return "moon.zzz.fill"
        case .needsAttention: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch state {
        case .notSetUp, .waiting: return .secondary
        case .caughtUp: return .green
        case .copying: return .accentColor
        case .needsAttention: return .orange
        }
    }
}

/// A line of text with a symbol, for warnings and notes.
struct NoteLine: View {
    let symbol: String
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(.caption)
        .foregroundStyle(tint == .secondary ? .secondary : .primary)
    }
}

/// One destination: its status in words, how complete each source's copy is, and its
/// problems. The problem count sits with the counts, so a full count is never shown
/// on its own while something could not be copied.
struct DestinationRow: View {
    let model: AppModel
    let destination: Destination
    let now: Date
    let showProblems: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "externaldrive.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(driveTint.gradient, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(destination.name).font(.system(size: 13.5, weight: .semibold))
                    if model.isActive(destination) {
                        Text(model.lastCheckedText(for: destination, now: now))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.isActive(destination), let report = model.reports[destination.id] {
                    ProgressRing(fraction: fraction(report))
                }
            }
            if model.isActive(destination) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Circle().fill(statusTint).frame(width: 7, height: 7)
                    Text(model.statusText(for: destination, now: now))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isAttention ? Color.orange : Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let report = model.reports[destination.id] {
                    VStack(spacing: 6) {
                        ForEach(report.scopeCounts, id: \.scope) { count in
                            SourceLine(count: count)
                        }
                    }
                    if report.problemCount > 0 {
                        Button(action: showProblems) {
                            HStack(spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(StatusWords.problems(report.problemCount))
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    if report.auditDue > 0 {
                        NoteLine(symbol: "clock.arrow.circlepath", text: StatusWords.auditDue(report.auditDue))
                    }
                    if let error = report.checksumsError,
                       model.statusText(for: destination, now: now) != StatusWords.checksumsError(error) {
                        NoteLine(symbol: "exclamationmark.triangle.fill", text: StatusWords.checksumsError(error), tint: .orange)
                    }
                }
            } else {
                // Without Pro, a destination beyond the free one is left alone: nothing to show.
                NoteLine(symbol: "lock.fill", text: ProLimits.lockedDestination)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func fraction(_ report: DestinationReport) -> Double {
        let total = report.scopeCounts.reduce(0) { $0 + $1.total }
        let verified = report.scopeCounts.reduce(0) { $0 + $1.verified }
        return total == 0 ? 0 : Double(verified) / Double(total)
    }

    private var isAttention: Bool {
        if case .needsAttention = model.displayStatus(for: destination) { return true }
        return false
    }

    private var statusTint: Color {
        switch model.displayStatus(for: destination) {
        case .caughtUp: return .green
        case .copying, .checking: return .accentColor
        case .needsAttention, .copiedAllBut, .pausedLowDisk: return .orange
        default: return .secondary
        }
    }

    private var driveTint: Color {
        model.isActive(destination) ? Color(red: 0.20, green: 0.36, blue: 0.62) : .gray
    }
}

/// One source's copy at a destination: its symbol, name and count, with a tick once all of
/// it is copied and verified, or a bar while it isn't.
private struct SourceLine: View {
    let count: ScopeCount

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(StatusWords.scopeName(count.scope)).font(.system(size: 12.5))
            Spacer(minLength: 8)
            if count.verified < count.total {
                ProgressView(value: Double(count.verified), total: Double(max(count.total, 1)))
                    .progressViewStyle(.linear)
                    .frame(width: 60)
                    .controlSize(.small)
            }
            Text("\(ScopeCount.grouped(count.verified)) of \(ScopeCount.grouped(count.total))")
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            Image(systemName: count.verified == count.total ? "checkmark.seal.fill" : "circle.dotted")
                .font(.system(size: 12))
                .foregroundStyle(count.verified == count.total ? Color.green : Color.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(StatusWords.scopeName(count.scope)): \(count.summary)")
    }

    private var symbol: String {
        if count.scope == "photos" { return "photo.fill" }
        if count.scope == "drive" { return "icloud.fill" }
        return "folder.fill"
    }

    private var tint: Color {
        if count.scope == "photos" { return Color(red: 0.93, green: 0.38, blue: 0.47) }
        if count.scope == "drive" { return Color(red: 0.26, green: 0.56, blue: 0.96) }
        return Color(red: 0.25, green: 0.69, blue: 0.72)
    }
}

/// How much of a destination is copied and verified, as a ring with the percentage in it.
private struct ProgressRing: View {
    let fraction: Double

    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 3.5)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(fraction >= 1 ? Color.green : Color.accentColor,
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(percent)
                .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(width: 34, height: 34)
        .accessibilityLabel("\(percent) copied and verified")
    }

    /// Never 100% until every item is: a near-complete copy shows 99%.
    private var percent: String {
        if fraction >= 1 { return "100%" }
        return "\(min(99, Int((fraction * 100).rounded(.down))))%"
    }
}
