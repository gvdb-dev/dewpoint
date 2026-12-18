import ArchiveCore
import SwiftUI

/// Every item that could not be copied to one destination, or whose copy failed a check,
/// with why and when. Each stays until it is copied or dismissed.
struct ProblemsView: View {
    let model: AppModel
    @State private var listHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let name = destinationName {
                HStack(alignment: .top, spacing: 12) {
                    if model.problems.isEmpty, !model.problemsLoading {
                        IconTile.destination(size: 38)
                    } else {
                        IconTile("exclamationmark.triangle.fill", color: Palette.warning, size: 38)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Problems at \(name)").font(.system(size: 15, weight: .semibold))
                        Text("Items still in their source are tried again on the next run. Dismiss one once you've seen it; it comes back if it fails again.")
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
                    // drawn at once; only the rows on screen are made.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.problems.enumerated()), id: \.element.listID) { index, problem in
                            VStack(alignment: .leading, spacing: 0) {
                                if index > 0 { RowDivider(tile: 30) }
                                ProblemRow(problem: problem) { model.dismiss(problem) }
                            }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                // A long list is as tall as allowed, without waiting for every row to be measured.
                .frame(height: model.problems.count > 12 ? 440 : min(max(listHeight, 60), 440))
                .card(padding: nil)
            }
        }
        .padding(20)
        .frame(width: 560)
        .task(id: model.problemsDestination) { await model.loadProblems() }
    }

    private var destinationName: String? {
        model.settings.destinations.first { $0.id == model.problemsDestination }?.name
    }
}

/// One problem: its source's tile, the file, why, and when, with Dismiss on the right.
private struct ProblemRow: View {
    let problem: ItemProblem
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            IconTile.source(problem.scope, size: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(problem.name).font(.system(size: 13, weight: .semibold))
                Text(problem.reason).font(.system(size: 12.5))
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(StatusWords.scopeName(problem.scope)), \(problem.when.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Dismiss", action: dismiss)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .font(.system(size: 12))
                .padding(.top, 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
    }
}

private extension ItemProblem {
    /// Unique in the list: one item id can be both a library photo and a Shared Album photo.
    var listID: String { "\(kind.rawValue)#\(itemID)" }
}
