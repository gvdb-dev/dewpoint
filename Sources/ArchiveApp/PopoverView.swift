import AppKit
import ArchiveCore
import SwiftUI

struct PopoverView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("DewPoint").font(.headline)
            if let error = model.startupError {
                Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if !model.settings.setupDone {
                Text("DewPoint isn't set up yet.").foregroundStyle(.secondary)
                Button("Set Up…") { open("setup") }
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.settings.destinations) { destination in
                            DestinationRow(model: model, destination: destination, now: context.date) {
                                model.showProblems(for: destination.id)
                                open("problems")
                            }
                        }
                    }
                }
                Divider()
                HStack {
                    Button(model.isRunning ? "Backing Up…" : "Back Up Now") { model.backUpNow() }
                        .disabled(model.isRunning)
                    Button("Check Everything") { model.checkEverything() }
                        .help("Also checks that every copied file is still at each destination.")
                }
                if model.fullQueued {
                    Text("Check Everything starts when this run ends.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                #if DEBUG
                if !DemoMode.isOn {
                    Button("Run Now") { model.runNowForTesting() }
                    Button("Open Log") { NSWorkspace.shared.open(model.log.url) }
                }
                #endif
                Spacer()
                Button("Settings…") { open("settings") }
                    .keyboardShortcut(",")
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 380)
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate()
    }
}

/// One destination: its status in words, how complete each source's copy is, and its
/// problems. The problem count sits beside the counts, so a full count is never shown
/// on its own while something could not be copied.
struct DestinationRow: View {
    let model: AppModel
    let destination: Destination
    let now: Date
    let showProblems: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(destination.name).font(.subheadline.weight(.semibold))
            if model.isActive(destination) {
                Text(model.statusText(for: destination, now: now))
                    .foregroundStyle(isAttention ? Color.orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // Not copied to without Pro, but still checked: what the checks find shows.
                Text(ProLimits.lockedDestination).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isAttention {
                    Text(model.statusText(for: destination, now: now)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(model.lastCheckedText(for: destination, now: now))
                .font(.caption).foregroundStyle(.secondary)
            if let report = model.reports[destination.id] {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(report.scopeCounts, id: \.scope) { count in
                            Text("\(StatusWords.scopeName(count.scope)): \(count.summary)")
                        }
                    }
                    Spacer(minLength: 8)
                    if report.problemCount > 0 {
                        Button(StatusWords.problems(report.problemCount), action: showProblems)
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                if report.auditDue > 0 {
                    Text(StatusWords.auditDue(report.auditDue)).font(.caption).foregroundStyle(.secondary)
                }
                if let error = report.checksumsError,
                   model.statusText(for: destination, now: now) != StatusWords.checksumsError(error) {
                    Text(StatusWords.checksumsError(error)).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var isAttention: Bool {
        if case .needsAttention = model.displayStatus(for: destination) { return true }
        return false
    }
}
