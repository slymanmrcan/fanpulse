import Foundation
import HardwareSMC
import ThermalControlCore

/// Outcome of `StartupFanReconcile.reconcile(client:handoff:)`.
public enum StartupReconcileOutcome: Sendable, Equatable {
    /// All fans were already in automatic mode and `Ftst == 0` (or absent).
    case cleanAlreadyAutomatic
    /// Orphan manual fan state (`F*Md == 1`, `F*md == 1`, `FS! != 0`, or `Ftst != 0`) was found and released.
    case reconciledToAutomatic(orphanedFans: [Int], ftstWasNonZero: Bool)
    /// Startup verification or release needs another watchdog pass. Fan IDs may still be unknown.
    case reconcilePendingRetry(orphanedFans: [Int], stuckFans: [Int], ftstWasNonZero: Bool)
    /// No controllable fans detected on this machine.
    case noControllableFans
}

/// Detects and cleans up orphaned manual fan locks left behind after a helper `SIGKILL` or crash.
public enum StartupFanReconcile {
    public static func reconcile(
        client: SMCClient,
        handoff: FanHandoff
    ) -> StartupReconcileOutcome {
        var orphanedFans: [Int] = []
        func unreadable() -> StartupReconcileOutcome {
            .reconcilePendingRetry(orphanedFans: orphanedFans, stuckFans: [], ftstWasNonZero: false)
        }
        guard let caps = try? handoff.detectCapabilities(forceRefresh: true) else {
            if (try? client.readUInt(key: "FNum", bypassInventory: true)) == 0 {
                return .noControllableFans
            }
            return unreadable()
        }

        switch caps.controlProtocol {
        case .appleSiliconM5, .appleSiliconM1ToM4:
            for fan in caps.fans {
                let modeKey = caps.modeKey(for: fan.index)
                guard let mode = try? client.readUInt(key: modeKey, bypassInventory: true) else {
                    return unreadable()
                }
                if mode == 1 {
                    orphanedFans.append(fan.index)
                }
            }
        case .intelBitmask:
            guard let mask = try? client.readUInt(key: "FS! ", bypassInventory: true) else {
                return unreadable()
            }
            for fan in caps.fans where (mask & (UInt64(1) << UInt64(fan.index))) != 0 {
                orphanedFans.append(fan.index)
            }
        }

        var ftstNonZero = false
        if caps.hasFtst {
            guard let value = try? client.readUInt(key: "Ftst", bypassInventory: true) else {
                return unreadable()
            }
            ftstNonZero = value != 0
        }

        guard !orphanedFans.isEmpty || ftstNonZero else {
            return .cleanAlreadyAutomatic
        }

        switch handoff.release() {
        case .released:
            return .reconciledToAutomatic(orphanedFans: orphanedFans, ftstWasNonZero: ftstNonZero)
        case .pendingRetry(let stuck):
            return .reconcilePendingRetry(
                orphanedFans: orphanedFans,
                stuckFans: stuck,
                ftstWasNonZero: ftstNonZero
            )
        }
    }
}
