/// The outcome of attempting to make all queued edit snapshots durable.
public enum PersistenceFlushResult: Equatable, Sendable {
    case success
    case failure(String)
    case cancelled

    public var succeeded: Bool {
        if case .success = self { return true }
        return false
    }
}
