import ArchiveCore
import SwiftUI

/// Every item that could not be copied to one destination, or whose copy failed a check,
/// with why and when. Each stays until it is copied or dismissed.
struct ProblemsView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let name = destinationName {
                Text("Problems at \(name)").font(.headline)
                Text("Items still in their source are tried again on the next run. Dismiss one once you've seen it; it comes back if it fails again.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.problems.isEmpty {
                Text("No problems.").foregroundStyle(.secondary)
                Spacer()
            } else {
                List(model.problems, id: \.listID) { problem in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(problem.name).fontWeight(.medium)
                            Text(problem.reason).font(.callout)
                            Text("\(StatusWords.scopeName(problem.scope)), \(problem.when.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Dismiss") { model.dismiss(problem) }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 300)
        .task(id: model.problemsDestination) { await model.loadProblems() }
    }

    private var destinationName: String? {
        model.settings.destinations.first { $0.id == model.problemsDestination }?.name
    }
}

private extension ItemProblem {
    /// Unique in the list: one item id can be both a library photo and a Shared Album photo.
    var listID: String { "\(kind.rawValue)#\(itemID)" }
}
