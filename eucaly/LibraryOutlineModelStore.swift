import Combine
import Foundation

@MainActor
final class LibraryOutlineModelStore: NSObject, ObservableObject {
    typealias ModelBuilder = @Sendable (
        [LibraryOutlineSourceItem],
        LibraryGrouping,
        URL?
    ) -> SidebarOutlineModel

    struct Presentation {
        let revision: LibraryOutlineRevision
        let model: SidebarOutlineModel
    }

    private struct SourceRevision: Equatable {
        let libraryRevision: Int
        let libraryRootURL: URL?
    }

    private enum GroupingState {
        case building(id: UUID, task: Task<SidebarOutlineModel, Never>)
        case ready(SidebarOutlineModel)
    }

    private struct Epoch {
        let revision: SourceRevision
        let sourceItems: [LibraryOutlineSourceItem]
        var groupings: [LibraryGrouping: GroupingState] = [:]

        func cancelBuilds() {
            for state in groupings.values {
                if case .building(_, let task) = state {
                    task.cancel()
                }
            }
        }
    }

    @Published private(set) var presentation: Presentation?

    private var epoch: Epoch?
    private var presentationRequestGeneration = 0
    private let modelBuilder: ModelBuilder

    override init() {
        modelBuilder = { sourceItems, grouping, libraryRootURL in
            LibraryOutlineSnapshot(
                sourceItems: sourceItems,
                grouping: grouping,
                libraryRootURL: libraryRootURL
            ).outlineModel
        }
        super.init()
    }

    init(modelBuilder: @escaping ModelBuilder) {
        self.modelBuilder = modelBuilder
        super.init()
    }

    func prepare(
        revision: LibraryOutlineRevision,
        sourceItems: () -> [LibraryOutlineSourceItem]
    ) async {
        // Builds may finish and populate their grouping cache out of order. Only
        // the most recent request is allowed to replace the visible presentation,
        // including when returning to the already-presented revision (A -> B -> A).
        presentationRequestGeneration &+= 1
        let requestGeneration = presentationRequestGeneration

        if presentation?.revision == revision {
            return
        }

        let sourceRevision = SourceRevision(
            libraryRevision: revision.libraryRevision,
            libraryRootURL: revision.libraryRootURL
        )
        if epoch?.revision != sourceRevision {
            epoch?.cancelBuilds()
            epoch = Epoch(revision: sourceRevision, sourceItems: sourceItems())
        }

        guard var currentEpoch = epoch else { return }

        let grouping = revision.grouping
        let buildID: UUID
        let buildTask: Task<SidebarOutlineModel, Never>
        switch currentEpoch.groupings[grouping] {
        case .ready(let cachedModel):
            presentation = Presentation(revision: revision, model: cachedModel)
            return
        case .building(let existingID, let existingTask):
            buildID = existingID
            buildTask = existingTask
        case nil:
            let newID = UUID()
            let items = currentEpoch.sourceItems
            let libraryRootURL = revision.libraryRootURL
            let modelBuilder = modelBuilder
            let task = Task.detached(priority: .userInitiated) {
                modelBuilder(items, grouping, libraryRootURL)
            }
            currentEpoch.groupings[grouping] = .building(id: newID, task: task)
            epoch = currentEpoch
            buildID = newID
            buildTask = task
        }

        let model = await buildTask.value

        guard epoch?.revision == sourceRevision else { return }
        if case .building(let activeID, _) = epoch?.groupings[grouping], activeID == buildID {
            epoch?.groupings[grouping] = .ready(model)
        }
        guard !Task.isCancelled,
              requestGeneration == presentationRequestGeneration
        else {
            return
        }
        presentation = Presentation(revision: revision, model: model)
    }
}
