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
            AppIcon(size: 26)
            Text("DewPoint").font(.system(size: 15, weight: .semibold))
            Spacer()
            if model.settings.setupDone {
                // Needs a look opens what fixes it; with nothing to open it is only a label
                // (no chevron), and the destination's row says what to do.
                if let fix = model.attentionFix {
                    Button { follow(fix) } label: {
                        StatePill(state: model.overallState, opens: true)
                    }
                    .buttonStyle(.plain)
                    .help(Self.help(fix))
                    .accessibilityLabel("Needs a look. \(Self.help(fix))")
                } else {
                    StatePill(state: model.overallState)
                }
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
                .accessibilityLabel("Settings")
                .keyboardShortcut(",")
            Button { NSApplication.shared.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit DewPoint")
                .accessibilityLabel("Quit DewPoint")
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

    private func follow(_ fix: AttentionFix) {
        switch fix {
        case .problems(let id):
            model.showProblems(for: id)
            open("problems")
        case .photosAccess:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
        case .sources:
            model.settingsTabWanted = .sources
            open("settings")
        case .destinations:
            model.settingsTabWanted = .destinations
            open("settings")
        }
    }

    private static func help(_ fix: AttentionFix) -> String {
        switch fix {
        case .problems: return "Show the problems"
        case .photosAccess: return "Open Photos access in System Settings"
        case .sources: return "Open the sources in Settings"
        case .destinations: return "Open the destinations in Settings"
        }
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
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                IconTile.destination(active: model.isActive(destination), size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(destination.name).font(.system(size: 13.5, weight: .semibold))
                    if model.isActive(destination) {
                        Text(model.lastCheckedText(for: destination, now: now))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                // Nothing to copy (every source empty) has no percentage, rather than 0%.
                if model.isActive(destination), let report = model.reports[destination.id],
                   let fraction = ScopeCount.completion(report.scopeCounts) {
                    ProgressRing(fraction: fraction)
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
                        ForEach(ScopeCount.inSourceOrder(report.scopeCounts), id: \.scope) { count in
                            SourceLine(count: count)
                        }
                    }
                    if needsLookCount > 0 {
                        Button(action: showProblems) {
                            HStack(spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(StatusWords.problems(needsLookCount))
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                            }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .overlay { if contrast == .increased { Capsule().strokeBorder(.orange, lineWidth: 1) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(StatusWords.problems(needsLookCount))
                    }
                    // Nothing to do about these, so no warning: only a quiet way to see them.
                    if tryAgainCount > 0 {
                        Button(action: showProblems) {
                            NoteLine(symbol: "arrow.clockwise", text: StatusWords.toTryAgain(tryAgainCount))
                        }
                        .buttonStyle(.plain)
                        .help("DewPoint tries these again by itself. Click to see them.")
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
        .card()
    }

    /// The same live count that turns the header to Needs a look, so the way into the
    /// problems is always there when it says so. (The report's own count is only redone
    /// when a scan or run ends, and every 30 s of copying.)
    private var needsLookCount: Int { model.needsLookCount(for: destination.id) }

    /// Failed files that are only tried again.
    private var tryAgainCount: Int { max(0, model.problemCount(for: destination.id) - needsLookCount) }

    private var isAttention: Bool {
        if case .needsAttention = model.displayStatus(for: destination) { return true }
        return false
    }

    private var statusTint: Color {
        switch model.displayStatus(for: destination) {
        case .caughtUp: return .green
        case .copying, .checking: return .accentColor
        case .needsAttention, .pausedLowDisk: return .orange
        case .copiedAllBut: return needsLookCount > 0 ? .orange : .secondary
        default: return .secondary
        }
    }
}

/// One source's copy at a destination: its symbol, name and count, with a tick once all of
/// it is copied and verified, or a bar while it isn't.
private struct SourceLine: View {
    let count: ScopeCount

    var body: some View {
        HStack(spacing: 8) {
            IconTile.source(count.scope, size: 20)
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(percent) copied and verified")
    }

    private var percent: String { StatusWords.percent(fraction) }
}
