import Foundation
import HelperXPC

/// Protocol abstracting privileged fan-control XPC calls so `HardwarePoller`
/// is 100% testable with in-memory mocks or anonymous XPC servers.
public protocol FanCommandClient: Sendable {
    func setFanTargets(_ targets: [Int: Double]) async throws(HelperXPCError) -> HelperCommandResponse
    func heartbeat() async throws(HelperXPCError) -> HelperCommandResponse
    func restoreAutomatic() async throws(HelperXPCError) -> HelperCommandResponse
    func getHelperState() async throws(HelperXPCError) -> HelperStateSnapshot
    func invalidate()
}

/// Live adapter wrapping `HelperXPCClient`.
public final class LiveFanCommandClient: FanCommandClient, Sendable {
    private let client: HelperXPCClient

    public init(client: HelperXPCClient) {
        self.client = client
    }

    public func setFanTargets(_ targets: [Int: Double]) async throws(HelperXPCError) -> HelperCommandResponse {
        try await client.setFanTargets(targets)
    }

    public func heartbeat() async throws(HelperXPCError) -> HelperCommandResponse {
        try await client.heartbeat()
    }

    public func restoreAutomatic() async throws(HelperXPCError) -> HelperCommandResponse {
        try await client.restoreAutomatic()
    }

    public func getHelperState() async throws(HelperXPCError) -> HelperStateSnapshot {
        try await client.getHelperState()
    }

    public func invalidate() {
        client.invalidate()
    }
}
