import SwiftUI
import SwiftData

// MARK: - Which nodes have lost their ink

/// What a node needs to be checked against its page's record, as plain
/// values: safe to hand to a background task (no model objects).
nonisolated struct NodeProbe: Sendable, Equatable {
    let id: UUID
    let pageID: UUID
    let strokeIDs: [String]
}

/// "Gone" is derived, never stored: a node whose strokes no longer resolve
/// in its page's record. Nothing is deleted because of it (M2 plan,
/// "Erase and placeholder behaviour").
nonisolated enum NodeInk {
    @MainActor
    static func probes(of nodes: [Link]) -> [NodeProbe] {
        nodes.map { NodeProbe(id: $0.id, pageID: $0.sourcePageID, strokeIDs: $0.strokeIDs ?? []) }
    }

    /// The probes whose ink is gone, judged by `regionExists(pageID, ids)`.
    /// A node whose ids don't parse can't be judged and is never "gone".
    static func goneIDs(_ probes: [NodeProbe], regionExists: (UUID, Set<UUID>) -> Bool) -> Set<UUID> {
        var gone: Set<UUID> = []
        for probe in probes {
            let ids = Set(probe.strokeIDs.compactMap(UUID.init(uuidString:)))
            guard !ids.isEmpty else { continue }
            if !regionExists(probe.pageID, ids) { gone.insert(probe.id) }
        }
        return gone
    }

    /// Reads each record through `DrawingStore.regionInk` (side-effect free).
    static func goneIDs(_ probes: [NodeProbe]) -> Set<UUID> {
        goneIDs(probes) { DrawingStore.regionInk(pageID: $0, ids: $1) != nil }
    }

    /// The same, off the main thread. `nonisolated static` and capture-free
    /// by construction, like `DrawingStore.saveDetached`: a `Task.detached`
    /// formed inside a main-actor view would run on the main thread.
    static func goneDetached(_ probes: [NodeProbe]) -> Task<Set<UUID>, Never> {
        Task.detached(priority: .utility) { goneIDs(probes) }
    }

    /// `goneDetached` with the record check injected (tests observe the
    /// thread it runs on, or point it at a temporary store).
    static func goneDetached(_ probes: [NodeProbe],
                             regionExists: @escaping @Sendable (UUID, Set<UUID>) -> Bool) -> Task<Set<UUID>, Never> {
        Task.detached(priority: .utility) { goneIDs(probes, regionExists: regionExists) }
    }

    /// What one page's probe left behind: the record it was judged against
    /// (date and size on disk), the nodes judged, and which of them are gone.
    struct PageResult: Equatable, Sendable {
        var stamp: InkStamp?
        var probeIDs: Set<UUID>
        var gone: Set<UUID>
    }

    /// Judges one page's nodes against its record in `store`, off the main
    /// thread - unless `previous` already was judged against the same record
    /// and the same nodes, in which case nothing is read and the result is
    /// nil. A page whose ink hasn't changed is never decoded again.
    static func recheckDetached(pageID: UUID, probes: [NodeProbe], previous: PageResult?,
                                store: DrawingStore) -> Task<PageResult?, Never> {
        Task.detached(priority: .utility) {
            let stamp = InkStamp(of: pageID, in: store)
            let ids = Set(probes.map(\.id))
            if let previous, previous.stamp == stamp, previous.probeIDs == ids { return nil }
            let gone = goneIDs(probes) { store.readRegionInk(pageID: $0, ids: $1) != nil }
            return PageResult(stamp: stamp, probeIDs: ids, gone: gone)
        }
    }
}
