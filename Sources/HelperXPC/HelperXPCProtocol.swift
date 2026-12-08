import Foundation

/// Shared constants for the privileged helper XPC service.
public enum HelperXPCConstants {
    public static let protocolVersion: Int = 1
    public static let machServiceName: String = "com.fanpulse.helper"
    public static let daemonPlistName: String = "com.fanpulse.helper.plist"
    public static let defaultAppBundleIdentifier: String = "com.fanpulse.app"
    public static let defaultHelperBundleIdentifier: String = "com.fanpulse.helper"
    public static let defaultHeartbeatIntervalSeconds: Double = 5.0
    public static let defaultHeartbeatTimeoutSeconds: Double = 15.0
}

/// Minimal XPC protocol using ONLY plain property-list types (`NSNumber`, `NSString`, `NSDictionary`).
/// No `NSSecureCoding` custom classes are exchanged over XPC, and clients can never send arbitrary SMC keys.
@objc public protocol FanControlXPCProtocol {
    func protocolVersion(reply: @escaping @Sendable (Int) -> Void)
    func setFanTargets(_ targets: [NSNumber: NSNumber], reply: @escaping @Sendable (NSDictionary) -> Void)
    func heartbeat(reply: @escaping @Sendable (NSDictionary) -> Void)
    func restoreAutomatic(reply: @escaping @Sendable (NSDictionary) -> Void)
    func getHelperState(reply: @escaping @Sendable (NSDictionary) -> Void)
}

/// Factory for the shared `NSXPCInterface`.
public enum FanControlXPCInterface {
    public static func makeInterface() -> NSXPCInterface {
        NSXPCInterface(with: FanControlXPCProtocol.self)
    }
}

/// Machine-readable error codes returned inside plain-plist XPC replies.
public enum HelperXPCErrorCode: String, Sendable, Equatable {
    case invalidTargets = "invalid_targets"
    case sessionOwnedByAnotherClient = "session_owned_by_another_client"
    case noActiveSession = "no_active_session"
    case systemSleeping = "system_sleeping"
    case helperTerminating = "helper_terminating"
    case handoffFailed = "handoff_failed"
    case releasePending = "release_pending"
    case internalError = "internal_error"
}

/// Errors surfaced by `HelperXPCClient` or code-signing validation.
public enum HelperXPCError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidCodeSigningRequirement(String)
    case connectionUnavailable(String)
    case protocolVersionMismatch(expected: Int, actual: Int)
    case malformedResponse
    case remoteError(code: HelperXPCErrorCode, message: String)

    public var description: String {
        switch self {
        case .invalidCodeSigningRequirement(let reason):
            return "Invalid code-signing requirement: \(reason)"
        case .connectionUnavailable(let reason):
            return "Helper XPC connection unavailable: \(reason)"
        case .protocolVersionMismatch(let expected, let actual):
            return "Helper XPC protocol version mismatch (expected \(expected), got \(actual))"
        case .malformedResponse:
            return "Malformed XPC plist response from helper"
        case .remoteError(let code, let message):
            return "Helper error [\(code.rawValue)]: \(message)"
        }
    }
}

/// Plain-plist-serializable snapshot of the privileged helper's live state.
public struct HelperStateSnapshot: Sendable, Equatable {
    public let protocolVersion: Int
    public let hasActiveHold: Bool
    public let ownerPID: Int32
    public let appliedTargets: [Int: Double]
    public let thermalFloorActive: Bool
    public let thermalFloorMaxCelsius: Double?
    public let isSleeping: Bool
    public let releasePending: Bool
    public let isTerminating: Bool
    public let lastError: String?
    public let helperPID: Int32

    public init(
        protocolVersion: Int = HelperXPCConstants.protocolVersion,
        hasActiveHold: Bool,
        ownerPID: Int32,
        appliedTargets: [Int: Double],
        thermalFloorActive: Bool,
        thermalFloorMaxCelsius: Double?,
        isSleeping: Bool,
        releasePending: Bool,
        isTerminating: Bool = false,
        lastError: String?,
        helperPID: Int32
    ) {
        self.protocolVersion = protocolVersion
        self.hasActiveHold = hasActiveHold
        self.ownerPID = ownerPID
        self.appliedTargets = appliedTargets
        self.thermalFloorActive = thermalFloorActive
        self.thermalFloorMaxCelsius = thermalFloorMaxCelsius
        self.isSleeping = isSleeping
        self.releasePending = releasePending
        self.isTerminating = isTerminating
        self.lastError = lastError
        self.helperPID = helperPID
    }

    public func toPlistDictionary() -> NSDictionary {
        var dict: [String: Any] = [
            "protocolVersion": NSNumber(value: protocolVersion),
            "hasActiveHold": NSNumber(value: hasActiveHold),
            "ownerPID": NSNumber(value: ownerPID),
            "appliedTargets": Self.encodeTargets(appliedTargets),
            "thermalFloorActive": NSNumber(value: thermalFloorActive),
            "isSleeping": NSNumber(value: isSleeping),
            "releasePending": NSNumber(value: releasePending),
            "isTerminating": NSNumber(value: isTerminating),
            "helperPID": NSNumber(value: helperPID),
        ]
        if let maxC = thermalFloorMaxCelsius, maxC.isFinite {
            dict["thermalFloorMaxCelsius"] = NSNumber(value: maxC)
        }
        if let err = lastError {
            dict["lastError"] = err as NSString
        }
        return dict as NSDictionary
    }

    public init?(plistDictionary dict: NSDictionary) {
        guard let protoNum = dict["protocolVersion"] as? NSNumber,
              let holdNum = dict["hasActiveHold"] as? NSNumber,
              let ownerNum = dict["ownerPID"] as? NSNumber,
              let floorNum = dict["thermalFloorActive"] as? NSNumber,
              let sleepNum = dict["isSleeping"] as? NSNumber,
              let releaseNum = dict["releasePending"] as? NSNumber,
              let helperPIDNum = dict["helperPID"] as? NSNumber
        else {
            return nil
        }

        let targetsDict = (dict["appliedTargets"] as? NSDictionary) ?? NSDictionary()
        let decodedTargets = Self.decodeTargets(targetsDict)
        let maxC = (dict["thermalFloorMaxCelsius"] as? NSNumber)?.doubleValue
        let termNum = (dict["isTerminating"] as? NSNumber)?.boolValue ?? false
        let lastErr = dict["lastError"] as? String

        self.init(
            protocolVersion: protoNum.intValue,
            hasActiveHold: holdNum.boolValue,
            ownerPID: ownerNum.int32Value,
            appliedTargets: decodedTargets,
            thermalFloorActive: floorNum.boolValue,
            thermalFloorMaxCelsius: maxC,
            isSleeping: sleepNum.boolValue,
            releasePending: releaseNum.boolValue,
            isTerminating: termNum,
            lastError: lastErr,
            helperPID: helperPIDNum.int32Value
        )
    }

    public static func encodeTargets(_ targets: [Int: Double]) -> NSDictionary {
        var result: [NSString: NSNumber] = [:]
        result.reserveCapacity(targets.count)
        for (fanIndex, rpm) in targets {
            result[String(fanIndex) as NSString] = NSNumber(value: rpm)
        }
        return result as NSDictionary
    }

    public static func decodeTargets(_ dict: NSDictionary) -> [Int: Double] {
        var result: [Int: Double] = [:]
        for (rawKey, rawVal) in dict {
            let fanIndex: Int?
            if let strKey = rawKey as? String {
                fanIndex = Int(strKey)
            } else if let numKey = rawKey as? NSNumber {
                fanIndex = numKey.intValue
            } else {
                fanIndex = nil
            }
            if let idx = fanIndex, let rpm = (rawVal as? NSNumber)?.doubleValue, rpm.isFinite {
                result[idx] = rpm
            }
        }
        return result
    }
}

/// Plain-plist-serializable response returned by mutating XPC commands.
public struct HelperCommandResponse: Sendable, Equatable {
    public let ok: Bool
    public let appliedTargets: [Int: Double]
    public let errorCode: HelperXPCErrorCode?
    public let errorMessage: String?
    public let state: HelperStateSnapshot

    public init(
        ok: Bool,
        appliedTargets: [Int: Double] = [:],
        errorCode: HelperXPCErrorCode? = nil,
        errorMessage: String? = nil,
        state: HelperStateSnapshot
    ) {
        self.ok = ok
        self.appliedTargets = appliedTargets
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.state = state
    }

    public func toPlistDictionary() -> NSDictionary {
        var dict: [String: Any] = [
            "ok": NSNumber(value: ok),
            "appliedTargets": HelperStateSnapshot.encodeTargets(appliedTargets),
            "state": state.toPlistDictionary(),
        ]
        if let code = errorCode {
            dict["errorCode"] = code.rawValue as NSString
        }
        if let msg = errorMessage {
            dict["errorMessage"] = msg as NSString
        }
        return dict as NSDictionary
    }

    public init?(plistDictionary dict: NSDictionary) {
        guard let okNum = dict["ok"] as? NSNumber,
              let stateDict = dict["state"] as? NSDictionary,
              let parsedState = HelperStateSnapshot(plistDictionary: stateDict)
        else {
            return nil
        }

        let appliedDict = (dict["appliedTargets"] as? NSDictionary) ?? NSDictionary()
        let parsedTargets = HelperStateSnapshot.decodeTargets(appliedDict)
        let codeStr = dict["errorCode"] as? String
        let parsedCode = codeStr.flatMap { HelperXPCErrorCode(rawValue: $0) }
        let msg = dict["errorMessage"] as? String

        self.init(
            ok: okNum.boolValue,
            appliedTargets: parsedTargets,
            errorCode: parsedCode,
            errorMessage: msg,
            state: parsedState
        )
    }
}
