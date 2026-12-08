import Foundation

/// Active single-owner manual control session inside `FanControlHelper`.
public struct HelperSession: Sendable, Equatable {
    public let connectionID: UUID
    public let ownerPID: Int32
    public var lastHeartbeatSeconds: Double
    public var requestedTargets: [Int: Double]

    public init(
        connectionID: UUID,
        ownerPID: Int32,
        lastHeartbeatSeconds: Double,
        requestedTargets: [Int: Double]
    ) {
        self.connectionID = connectionID
        self.ownerPID = ownerPID
        self.lastHeartbeatSeconds = lastHeartbeatSeconds
        self.requestedTargets = requestedTargets
    }
}

/// Outcome of attempting to acquire or update the single-owner session.
public enum SessionAcquireResult: Sendable, Equatable {
    case granted(HelperSession)
    case rejectedOwnedByAnother(ownerPID: Int32, ownerConnectionID: UUID)
}

/// Single-owner session registry with 15-second heartbeat watchdog expiration.
public struct SessionRegistry: Sendable, Equatable {
    public let heartbeatTimeoutSeconds: Double
    public private(set) var activeSession: HelperSession?

    public init(heartbeatTimeoutSeconds: Double = 15.0) {
        self.heartbeatTimeoutSeconds = max(1.0, heartbeatTimeoutSeconds)
        self.activeSession = nil
    }

    public var hasActiveSession: Bool {
        activeSession != nil
    }

    /// Acquires or updates ownership for `(connectionID, pid)`.
    /// Rejects if another connection currently holds an active session.
    public mutating func acquireOrUpdate(
        connectionID: UUID,
        pid: Int32,
        targets: [Int: Double],
        nowSeconds: Double
    ) -> SessionAcquireResult {
        if let current = activeSession, current.connectionID != connectionID {
            return .rejectedOwnedByAnother(
                ownerPID: current.ownerPID,
                ownerConnectionID: current.connectionID
            )
        }

        let updated = HelperSession(
            connectionID: connectionID,
            ownerPID: pid,
            lastHeartbeatSeconds: nowSeconds,
            requestedTargets: targets
        )
        activeSession = updated
        return .granted(updated)
    }

    /// Updates the heartbeat timestamp for the current owner.
    /// Returns `true` if `connectionID` is the active owner.
    public mutating func recordHeartbeat(connectionID: UUID, nowSeconds: Double) -> Bool {
        guard var current = activeSession, current.connectionID == connectionID else {
            return false
        }
        current.lastHeartbeatSeconds = nowSeconds
        activeSession = current
        return true
    }

    /// Releases the session if owned by `connectionID` (or unconditionally when `force == true`).
    /// Returns `true` if a session was cleared.
    @discardableResult
    public mutating func release(connectionID: UUID?, force: Bool = false) -> Bool {
        guard let current = activeSession else {
            return false
        }
        if force || current.connectionID == connectionID {
            activeSession = nil
            return true
        }
        return false
    }

    /// Checks whether the active session's heartbeat has expired (`now - lastHeartbeat >= timeout`).
    /// If expired, clears the session and returns the expired session.
    public mutating func expireIfTimedOut(nowSeconds: Double) -> HelperSession? {
        guard let current = activeSession else {
            return nil
        }
        if (nowSeconds - current.lastHeartbeatSeconds) >= heartbeatTimeoutSeconds {
            activeSession = nil
            return current
        }
        return nil
    }
}
