import Synchronization

/// Cached inventory of SMC keys discovered via `#KEY` enumeration.
/// When complete, avoids redundant `IOConnectCallStructMethod` calls for nonexistent keys.
public final class SMCKeyInventory: Sendable {
    public struct Snapshot: Sendable {
        public let keys: Set<SMCKey>
        public let isComplete: Bool
        public let totalReported: Int
    }

    private let state = Mutex<Snapshot?>(nil)

    public init() {}

    public func update(keys: Set<SMCKey>, isComplete: Bool, totalReported: Int) {
        state.withLock { current in
            current = Snapshot(keys: keys, isComplete: isComplete, totalReported: totalReported)
        }
    }

    public func invalidate() {
        state.withLock { current in
            current = nil
        }
    }

    public func snapshot() -> Snapshot? {
        state.withLock { $0 }
    }

    /// Returns `true` if present, `false` if definitively absent (inventory complete),
    /// or `nil` if the inventory has not been completely built.
    public func contains(_ key: SMCKey) -> Bool? {
        state.withLock { current in
            guard let current else { return nil }
            if current.keys.contains(key) {
                return true
            }
            return current.isComplete ? false : nil
        }
    }
}
