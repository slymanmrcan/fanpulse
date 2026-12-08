import Foundation
import Synchronization

/// Thread-safe, Swift 6 `Sendable` async/await XPC client for `FanControlHelper`.
/// Applies mutual code-signing pinning (`setCodeSigningRequirement`) before `resume()`.
public final class HelperXPCClient: Sendable {
    private enum ConnectionTarget: Sendable {
        case machService(String)
        case anonymousEndpoint(UncheckedEndpoint)
    }

    private struct UncheckedEndpoint: @unchecked Sendable {
        let endpoint: NSXPCListenerEndpoint
    }

    private struct UncheckedConnection: @unchecked Sendable {
        let connection: NSXPCConnection
    }

    private struct ConnectionBox: Sendable {
        var connection: UncheckedConnection?
        var isInvalidated: Bool = false
    }

    private let target: ConnectionTarget
    private let signingMode: CodeSigningMode
    private let state = Mutex(ConnectionBox())
    private let onInvalidation: (@Sendable () -> Void)?

    /// Connects to the installed `SMAppService.daemon` Mach service with strict code-signing pinning.
    public init(
        machServiceName: String = HelperXPCConstants.machServiceName,
        signingPolicy: CodeSigningPolicy,
        onInvalidation: (@Sendable () -> Void)? = nil
    ) throws(HelperXPCError) {
        _ = try signingPolicy.requirementString()
        self.target = .machService(machServiceName)
        self.signingMode = .enforced(signingPolicy)
        self.onInvalidation = onInvalidation
    }

    /// Connects to an anonymous `NSXPCListenerEndpoint` (used for end-to-end unit/integration tests).
    public init(
        endpoint: NSXPCListenerEndpoint,
        signingMode: CodeSigningMode = .insecureAnonymousTestingOnly,
        onInvalidation: (@Sendable () -> Void)? = nil
    ) throws(HelperXPCError) {
        _ = try signingMode.resolvedRequirement()
        self.target = .anonymousEndpoint(UncheckedEndpoint(endpoint: endpoint))
        self.signingMode = signingMode
        self.onInvalidation = onInvalidation
    }

    deinit {
        invalidate()
    }

    /// Permanently invalidates the underlying XPC connection.
    /// The helper's `invalidationHandler` will immediately release fans to macOS automatic control.
    public func invalidate() {
        let conn: UncheckedConnection? = state.withLock { box in
            box.isInvalidated = true
            let current = box.connection
            box.connection = nil
            return current
        }
        conn?.connection.invalidate()
    }

    // MARK: - XPC API

    public func protocolVersion() async throws(HelperXPCError) -> Int {
        let conn = try activeConnection()
        return try await withXPCProxy(on: conn, timeoutSeconds: 5.0) { proxy, finish in
            proxy.protocolVersion { version in
                finish(.success(version))
            }
        }
    }

    public func setFanTargets(_ targets: [Int: Double]) async throws(HelperXPCError) -> HelperCommandResponse {
        let conn = try activeConnection()
        var mutableTargets: [NSNumber: NSNumber] = [:]
        mutableTargets.reserveCapacity(targets.count)
        for (fanIndex, rpm) in targets {
            mutableTargets[NSNumber(value: fanIndex)] = NSNumber(value: rpm)
        }
        let nsTargets = mutableTargets

        // Allow up to 25s for slow M4 stopped-fan handoffs (20s hardware budget + margin).
        return try await withXPCProxy(on: conn, timeoutSeconds: 25.0) { proxy, finish in
            proxy.setFanTargets(nsTargets) { reply in
                if let response = HelperCommandResponse(plistDictionary: reply) {
                    finish(.success(response))
                } else {
                    finish(.failure(.malformedResponse))
                }
            }
        }
    }

    public func heartbeat() async throws(HelperXPCError) -> HelperCommandResponse {
        let conn = try activeConnection()
        return try await withXPCProxy(on: conn, timeoutSeconds: 5.0) { proxy, finish in
            proxy.heartbeat { reply in
                if let response = HelperCommandResponse(plistDictionary: reply) {
                    finish(.success(response))
                } else {
                    finish(.failure(.malformedResponse))
                }
            }
        }
    }

    public func restoreAutomatic() async throws(HelperXPCError) -> HelperCommandResponse {
        let conn = try activeConnection()
        return try await withXPCProxy(on: conn, timeoutSeconds: 5.0) { proxy, finish in
            proxy.restoreAutomatic { reply in
                if let response = HelperCommandResponse(plistDictionary: reply) {
                    finish(.success(response))
                } else {
                    finish(.failure(.malformedResponse))
                }
            }
        }
    }

    public func getHelperState() async throws(HelperXPCError) -> HelperStateSnapshot {
        let conn = try activeConnection()
        return try await withXPCProxy(on: conn, timeoutSeconds: 5.0) { proxy, finish in
            proxy.getHelperState { reply in
                if let snapshot = HelperStateSnapshot(plistDictionary: reply) {
                    finish(.success(snapshot))
                } else {
                    finish(.failure(.malformedResponse))
                }
            }
        }
    }

    // MARK: - Connection Lifecycle

    private func activeConnection() throws(HelperXPCError) -> NSXPCConnection {
        if let existing = state.withLock({ $0.connection }) {
            return existing.connection
        }

        let requirement = try signingMode.resolvedRequirement()

        let created: NSXPCConnection
        switch target {
        case .machService(let name):
            created = NSXPCConnection(machServiceName: name, options: .privileged)
        case .anonymousEndpoint(let wrapper):
            created = NSXPCConnection(listenerEndpoint: wrapper.endpoint)
        }
        let wrappedCreated = UncheckedConnection(connection: created)

        created.remoteObjectInterface = FanControlXPCInterface.makeInterface()
        if let req = requirement {
            created.setCodeSigningRequirement(req)
        }

        created.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.state.withLock { box in
                if box.connection?.connection === wrappedCreated.connection {
                    box.connection = nil
                }
            }
            self.onInvalidation?()
        }

        created.interruptionHandler = { [weak self] in
            guard let self else { return }
            self.state.withLock { box in
                if box.connection?.connection === wrappedCreated.connection {
                    box.connection = nil
                }
            }
        }

        let stored: UncheckedConnection? = state.withLock { box in
            if box.isInvalidated {
                return nil
            }
            if let already = box.connection {
                return already
            }
            box.connection = wrappedCreated
            return wrappedCreated
        }

        guard let active = stored else {
            created.invalidate()
            throw .connectionUnavailable("Client has been invalidated")
        }

        if active.connection === created {
            created.resume()
        } else {
            created.invalidate()
        }
        return active.connection
    }

    private func withXPCProxy<T: Sendable>(
        on connection: NSXPCConnection,
        timeoutSeconds: Double = 5.0,
        _ invoke: @escaping @Sendable (FanControlXPCProtocol, @escaping @Sendable (Result<T, HelperXPCError>) -> Void) -> Void
    ) async throws(HelperXPCError) -> T {
        let result: Result<T, HelperXPCError> = await withCheckedContinuation { continuation in
            let resumed = Mutex(false)
            let finish: @Sendable (Result<T, HelperXPCError>) -> Void = { outcome in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: outcome)
                }
            }

            let timeoutMs = max(500, Int(timeoutSeconds * 1000.0))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(timeoutMs)) {
                finish(.failure(.connectionUnavailable("Helper XPC request timed out after \(Int(timeoutSeconds))s")))
            }

            let rawProxy = connection.remoteObjectProxyWithErrorHandler { error in
                finish(.failure(.connectionUnavailable(error.localizedDescription)))
            }

            guard let proxy = rawProxy as? FanControlXPCProtocol else {
                finish(.failure(.connectionUnavailable("Failed to cast remoteObjectProxy to FanControlXPCProtocol")))
                return
            }

            invoke(proxy, finish)
        }

        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }
}
