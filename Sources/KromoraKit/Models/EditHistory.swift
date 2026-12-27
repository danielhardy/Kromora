import Foundation

/// Bounded undo/redo state for one photo.
///
/// History stores only value-state documents. Rendered images and Core Image objects never enter
/// the history, so a long editing session has a predictable memory cost.
struct EditHistory: Sendable, Equatable {
    static let maximumDepth = 100

    /// A document to return to, plus the photographer-facing name of the edit that left it.
    /// `actionName` is nil when no single control or section describes the edit (and for history
    /// restored from durable revisions), so the menu falls back to plain "Undo"/"Redo".
    ///
    /// `cost` is `document.estimatedRetentionBytes`, estimated once when the entry is created so
    /// summing a history never rescans documents.
    struct Entry: Sendable, Equatable {
        let document: EditDocument
        let actionName: String?
        let cost: Int
        var durableRestore: DurableRestore?

        struct DurableRestore: Sendable, Equatable {
            let previousRevision: UInt64
            let restoredRevision: UInt64
        }

        init(
            document: EditDocument, actionName: String?, durableRestore: DurableRestore? = nil
        ) {
            self.document = document
            self.actionName = actionName
            self.cost = document.estimatedRetentionBytes
            self.durableRestore = durableRestore
        }
    }

    private(set) var undoSnapshots: [Entry] = []
    private(set) var redoSnapshots: [Entry] = []
    private var groupingStart: EditDocument?
    private var groupingStartCost = 0
    /// Whether the open group changed the document at any point, even if it later changed back.
    private var groupingChanged = false

    /// Name of the edit Undo would revert.
    var undoActionName: String? { undoSnapshots.last?.actionName }
    /// Name of the edit Redo would reapply.
    var redoActionName: String? { redoSnapshots.last?.actionName }

    var canUndo: Bool { !undoSnapshots.isEmpty }
    var canRedo: Bool { !redoSnapshots.isEmpty }
    var isGrouping: Bool { groupingStart != nil }
    var undoCount: Int { undoSnapshots.count }
    var redoCount: Int { redoSnapshots.count }

    /// Estimated payload bytes retained by the undo stack, redo stack, and any open gesture
    /// group's start document (saturating). The current document is charged by the owner.
    var retainedBytes: Int {
        var total = groupingStart == nil ? 0 : groupingStartCost
        for entry in undoSnapshots { total = Self.saturatingAdd(total, entry.cost) }
        for entry in redoSnapshots { total = Self.saturatingAdd(total, entry.cost) }
        return total
    }

    private static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? Int.max : sum
    }

    mutating func beginGrouping(document: EditDocument) {
        guard groupingStart == nil else { return }
        groupingStart = document
        groupingStartCost = document.estimatedRetentionBytes
        groupingChanged = false
    }

    /// Close the gesture group and report whether the document changed during it, which means a
    /// revision is written and can prune the ones that durable restore links point to.
    @discardableResult
    mutating func endGrouping(document: EditDocument) -> Bool {
        guard let start = groupingStart else { return false }
        groupingStart = nil
        groupingStartCost = 0
        let changed = groupingChanged || start != document
        if changed { discardDurableRestoreLinks() }
        guard start != document else { return changed }
        redoSnapshots.removeAll(keepingCapacity: true)
        appendUndo(start, producing: document)
        return true
    }

    mutating func recordChange(from old: EditDocument, to new: EditDocument) {
        guard old != new else { return }
        guard groupingStart == nil else {
            groupingChanged = true
            return
        }
        redoSnapshots.removeAll(keepingCapacity: true)
        discardDurableRestoreLinks()
        appendUndo(old, producing: new)
    }

    mutating func adoptDurableRestore(
        previousDocument: EditDocument, previousRevision: UInt64, restoredRevision: UInt64
    ) {
        redoSnapshots.removeAll(keepingCapacity: true)
        undoSnapshots.append(
            Entry(
                document: previousDocument, actionName: nil,
                durableRestore: .init(
                    previousRevision: previousRevision, restoredRevision: restoredRevision)
            ))
        trim(&undoSnapshots)
        groupingStart = nil
        groupingStartCost = 0
    }

    /// Turn durable restore steps into plain ones. Edits them in place so an ordinary edit does not
    /// re-estimate the cost of every retained document.
    mutating func discardDurableRestoreLinks() {
        for index in undoSnapshots.indices { undoSnapshots[index].durableRestore = nil }
        for index in redoSnapshots.indices { redoSnapshots[index].durableRestore = nil }
    }

    func durableTarget(for direction: EditorDocumentCoordinator.DurableNavigationDirection) -> Entry? {
        switch direction {
        case .undo: undoSnapshots.last?.durableRestore == nil ? nil : undoSnapshots.last
        case .redo: redoSnapshots.last?.durableRestore == nil ? nil : redoSnapshots.last
        }
    }

    mutating func completeDurableNavigation(
        _ direction: EditorDocumentCoordinator.DurableNavigationDirection, current: EditDocument
    ) {
        switch direction {
        case .undo:
            guard let entry = undoSnapshots.last, let link = entry.durableRestore else { return }
            undoSnapshots.removeLast()
            redoSnapshots.append(
                Entry(
                    document: current, actionName: nil,
                    durableRestore: .init(
                        previousRevision: link.previousRevision,
                        restoredRevision: link.restoredRevision)))
            trim(&redoSnapshots)
        case .redo:
            guard let entry = redoSnapshots.last, let link = entry.durableRestore else { return }
            redoSnapshots.removeLast()
            undoSnapshots.append(
                Entry(
                    document: current, actionName: nil,
                    durableRestore: .init(
                        previousRevision: link.previousRevision,
                        restoredRevision: link.restoredRevision)))
            trim(&undoSnapshots)
        }
    }

    mutating func adoptTimeline(before documents: [EditDocument]) {
        undoSnapshots = documents.suffix(Self.maximumDepth).map { Entry(document: $0, actionName: nil) }
        redoSnapshots.removeAll(keepingCapacity: true)
        groupingStart = nil
        groupingStartCost = 0
    }

    mutating func undo(current: EditDocument) -> EditDocument? {
        guard let previous = undoSnapshots.popLast() else { return nil }
        appendRedo(current, named: previous.actionName)
        return previous.document
    }

    mutating func redo(current: EditDocument) -> EditDocument? {
        guard let next = redoSnapshots.popLast() else { return nil }
        undoSnapshots.append(Entry(document: current, actionName: next.actionName))
        trim(&undoSnapshots)
        return next.document
    }

    private mutating func appendUndo(_ document: EditDocument, producing edited: EditDocument) {
        undoSnapshots.append(Entry(document: document, actionName: EditActionName.make(from: document, to: edited)))
        trim(&undoSnapshots)
    }

    private mutating func appendRedo(_ document: EditDocument, named actionName: String?) {
        redoSnapshots.append(Entry(document: document, actionName: actionName))
        trim(&redoSnapshots)
    }

    private func trim(_ snapshots: inout [Entry]) {
        let excess = snapshots.count - Self.maximumDepth
        if excess > 0 { snapshots.removeFirst(excess) }
    }
}

/// The unsaved edit state retained for one photo while the app is open.
struct PhotoEditSession: Sendable, Equatable {
    var document = EditDocument()
    var history = EditHistory()
}
