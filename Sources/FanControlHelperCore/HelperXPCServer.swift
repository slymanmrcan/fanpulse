import Foundation
import HelperXPC
import Synchronization

/// Per-connection XPC exported object binding incoming calls to `(connectionID, pid)`.
private final class ClientSessionBridge: NSObject, FanControlXPCProtocol, Sendable {
    let connectionID: UUID
    let clientPID: Int32
    let controller: HelperController

    init(connectionID: UUID, clientPID: Int32, controller: HelperController) {
        self.connectionID = connectionID
        self.clientPID = clientPID
        self.controller = controller
    }

    func protocolVersion(reply: @escaping @Sendable (Int) -> Void) {
        reply(HelperXPCConstants.protocolVersion)
    }

    func setFanTargets(_ targets: [NSNumber: NSNumber], reply: @escaping @Sendable (NSDictionary) -> Void) {
        var decoded: [Int: Double] = [:]
        decoded.reserveCapacity(targets.count)
        for (rawKey, rawVal) in targets {
            decoded[rawKey.intValue] = rawVal.doubleValue
        }
        let response = controller.setFanTargets(
            connectionID: connectionID,
            pid: clientPID,
            targets: decoded
        )
        reply(response.toPlistDictionary())
    }

    func heartbeat(reply: @escaping @Sendable (NSDictionary) -> Void) {
        let response = controller.heartbeat(connectionID: connectionID, pid: clientPID)
        reply(response.toPlistDictionary())
    }

    func restoreAutomatic(reply: @escaping @Sendable (NSDictionary) -> Void) {
        let response = controller.restoreAutomatic(connectionID: connectionID, pid: clientPID)
        reply(response.toPlistDictionary())
    }

    func getHelperState(reply: @escaping @Sendable (NSDictionary) -> Void) {
        let snapshot = controller.getHelperState()
        reply(snapshot.toPlistDictionary())
    }
}

/// `NSXPCListener` host for `FanControlHelper`.
/// Supports both production `SMAppService.daemon` Mach services (with mandatory code-signing pinning)
/// and anonymous `NSXPCListener.anonymous()` endpoints for end-to-end tests.
public final class HelperXPCServer: NSObject, NSXPCListenerDelegate, Sendable {
    private struct UncheckedListener: @unchecked Sendable {
        let listener: NSXPCListener
    }

    private struct UncheckedConnection: @unchecked Sendable {
        let connection: NSXPCConnection
    }

    private struct ActiveConnectionsBox: Sendable {
        var connections: [UUID: UncheckedConnection] = [:]
    }

    private let listenerBox: UncheckedListener
    private let controller: HelperController
    private let requirementString: String?
    private let activeConnections = Mutex(ActiveConnectionsBox())

    /// Production Mach service listener with strict code-signing pinning (`CodeSigningPolicy`).
    public init(
        machServiceName: String = HelperXPCConstants.machServiceName,
        clientSigningPolicy: CodeSigningPolicy,
        controller: HelperController
    ) throws(HelperXPCError) {
        self.requirementString = try clientSigningPolicy.requirementString()
        self.listenerBox = UncheckedListener(listener: NSXPCListener(machServiceName: machServiceName))
        self.controller = controller
        super.init()
        self.listenerBox.listener.delegate = self
    }

    /// Anonymous listener for in-process end-to-end XPC tests.
    public init(
        anonymousWithSigningMode signingMode: CodeSigningMode = .insecureAnonymousTestingOnly,
        controller: HelperController
    ) throws(HelperXPCError) {
        self.requirementString = try signingMode.resolvedRequirement()
        self.listenerBox = UncheckedListener(listener: NSXPCListener.anonymous())
        self.controller = controller
        super.init()
        self.listenerBox.listener.delegate = self
    }

    public var endpoint: NSXPCListenerEndpoint {
        listenerBox.listener.endpoint
    }

    public func resume() {
        listenerBox.listener.resume()
    }

    public func invalidate() {
        listenerBox.listener.invalidate()
        let conns: [UncheckedConnection] = activeConnections.withLock { box in
            let list = Array(box.connections.values)
            box.connections.removeAll()
            return list
        }
        for conn in conns {
            conn.connection.invalidate()
        }
    }

    public func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        if let req = requirementString {
            newConnection.setCodeSigningRequirement(req)
        }

        let connectionID = UUID()
        let clientPID = newConnection.processIdentifier

        newConnection.exportedInterface = FanControlXPCInterface.makeInterface()
        newConnection.exportedObject = ClientSessionBridge(
            connectionID: connectionID,
            clientPID: clientPID,
            controller: controller
        )

        newConnection.invalidationHandler = { [weak self] in
            guard let self else { return }
            _ = self.activeConnections.withLock { box in
                box.connections.removeValue(forKey: connectionID)
            }
            self.controller.handleConnectionInvalidated(connectionID: connectionID)
        }

        newConnection.interruptionHandler = { [weak self] in
            guard let self else { return }
            self.controller.handleConnectionInvalidated(connectionID: connectionID)
        }

        let wrapped = UncheckedConnection(connection: newConnection)
        activeConnections.withLock { box in
            box.connections[connectionID] = wrapped
        }
        newConnection.resume()
        return true
    }
}
