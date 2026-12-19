import ArchiveCore
import SwiftUI

/// Every item that could not be copied to one destination, or whose copy failed a check,
/// with why and when. Each stays until it is copied or dismissed. Those that need a look come
/// first; the rest are only tried again.
struct ProblemsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let name = destinationName {
                HStack(alignment: .top, spacing: 12) {
                    if model.problems.isEmpty, !model.problemsLoading {
                        IconTile.destination(size: 38)
                    } else {
                        IconTile(anyNeedsLook ? "exclamationmark.triangle.fill" : "arrow.clockwise",
                                 color: anyNeedsLook ? Palette.warning : Palette.destination, size: 38)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(onlyTriedAgain ? "Files to try again at \(name)" : "Problems at \(name)").font(.system(size: 15, weight: .semibold))
                        Text(onlyTriedAgain
                             ? "DewPoint tries these again by itself. You don't need to do anything."
                             : "Grouped by what went wrong. Each group says what DewPoint does next and whether it's safe to dismiss.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if model.problems.isEmpty, model.problemsLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Loading problems\u{2026}").font(.system(size: 13.5, weight: .semibold))
                    Text("This can take a while when DewPoint is busy checking for new files.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .card(padding: nil)
            } else if model.problems.isEmpty {
                VStack(spacing: 10) {
                    IconTile("checkmark", color: Palette.done, size: 44)
                    Text("No problems").font(.system(size: 13.5, weight: .semibold))
                    Text("Nothing to look at here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .card(padding: nil)
            } else {
                ScrollView {
                    // Lazy: thousands of problems (a source failing every item) must not all be
                    // drawn at once; only what is on screen is made.
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(ProblemGroup.groups(model.problems)) { group in
                            ProblemGroupCard(group: group, dismissAll: { model.dismissAll(group.items) },
                                             dismiss: { model.dismiss($0) })
                        }
                    }
                }
                .frame(height: 460)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task(id: model.problemsDestination) { await model.loadProblems() }
    }

    private var anyNeedsLook: Bool { model.problems.contains(where: \.needsLook) }
    private var onlyTriedAgain: Bool { !model.problems.isEmpty && !anyNeedsLook }

    private var destinationName: String? {
        model.settings.destinations.first { $0.id == model.problemsDestination }?.name
    }
}

/// Problems with the same reason, whether their items are still in the source, and whether
/// they need a look.
struct ProblemGroup: Identifiable {
    let reason: String
    let inSource: Bool
    let attention: ItemProblem.Attention
    var needsLook: Bool { attention != .none }
    let items: [ItemProblem]
    var id: String { "\(attention)#\(inSource)#\(reason)" }

    /// Those that need a look first, then the largest group.
    static func groups(_ problems: [ItemProblem]) -> [ProblemGroup] {
        Dictionary(grouping: problems) { "\($0.attention)#\($0.inSource)#\($0.reason)" }.values
            .map { ProblemGroup(reason: $0[0].reason, inSource: $0[0].inSource, attention: $0[0].attention,
                                items: $0) }
            .sorted { $0.needsLook != $1.needsLook ? $0.needsLook : $0.items.count != $1.items.count ? $0.items.count > $1.items.count : $0.reason < $1.reason }
    }

    /// What DewPoint does about them, and what dismissing means.
    var whatNext: String {
        if reason.hasPrefix("Couldn't be read to check it") {
            return "These are on the NAS, but couldn't be read back to check them. DewPoint checks them again on the next run. Dismissing counts them as fine."
        }
        switch attention {
        case .none:
            return "DewPoint tries these again on every run. If they keep failing for a day, it tells you."
        case .needsUser:
            return "The NAS is out of room. Free some space there, and DewPoint copies these on the next run."
        case .keepsFailing:
            return "These have kept failing for a day or more. DewPoint still tries them on every run, but check that they open on this Mac. Dismissing hides them until they've failed for another day."
        case .badCopy where !inSource:
            return "The copy on the NAS is missing or damaged, and the original is no longer in your library, so DewPoint can't copy these again."
        case .badCopy:
            return "The copy on the NAS is missing or damaged, so DewPoint copies these again on the next run. Dismissing only hides them here."
        case .gone:
            return "No longer in your library and not on the NAS, so DewPoint won't try again. Dismiss them once you're sure you don't need them."
        }
    }

    var symbol: String { attention == .none ? "arrow.clockwise" : "exclamationmark.triangle.fill" }

    /// "7,692 photos" style count, by the source of the first item.
    var countText: String {
        let scopes = Set(items.map(\.scope))
        let noun = scopes == ["photos"] || scopes == ["shared"] ? "photo" : "file"
        return "\(ScopeCount.grouped(items.count)) \(noun)\(items.count == 1 ? "" : "s")"
    }
}

/// One group: how many, why, what happens next, Dismiss All, and its files on request.
private struct ProblemGroupCard: View {
    let group: ProblemGroup
    let dismissAll: () -> Void
    let dismiss: (ItemProblem) -> Void
    @State private var showFiles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 11) {
                IconTile(group.symbol, color: group.needsLook ? Palette.warning : Palette.destination, size: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.countText).font(.system(size: 13, weight: .semibold))
                    Text(group.reason).font(.system(size: 12.5))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(group.whatNext).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(group.items.count == 1 ? "Dismiss" : "Dismiss All", action: dismissAll)
                    .font(.system(size: 12))
            }
            Button(showFiles ? "Hide the \(group.countText)" : "Show the \(group.countText)") { showFiles.toggle() }
                .buttonStyle(.borderless)
                .font(.system(size: 12))
                .padding(.leading, 41)
            if showFiles {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(group.items, id: \.listID) { problem in
                        HStack(spacing: 8) {
                            Text(problem.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(problem.when.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                            Button("Dismiss") { dismiss(problem) }
                                .buttonStyle(.borderless).foregroundStyle(.secondary).font(.system(size: 11.5))
                        }
                        .padding(.vertical, 4)
                    }
                }
                .padding(.leading, 41)
            }
        }
        .padding(12)
        .card(padding: nil)
    }
}

private extension ItemProblem {
    /// Unique in the list: one item id can be both a library photo and a Shared Album photo.
    var listID: String { "\(kind.rawValue)#\(itemID)" }
}
