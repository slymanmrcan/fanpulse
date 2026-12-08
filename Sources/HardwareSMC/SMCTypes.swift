import Foundation

/// A 4-byte ASCII AppleSMC key (e.g. "FNum", "Tp09", "#KEY").
public struct SMCKey: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public init?(_ string: String) {
        let utf8 = Array(string.utf8)
        guard utf8.count == 4, utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else {
            return nil
        }
        self.rawValue = (UInt32(utf8[0]) << 24)
            | (UInt32(utf8[1]) << 16)
            | (UInt32(utf8[2]) << 8)
            | UInt32(utf8[3])
    }

    public var stringValue: String {
        let bytes: [UInt8] = [
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    public var description: String { stringValue }

    public static func < (lhs: SMCKey, rhs: SMCKey) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// A 4-byte AppleSMC data type tag (e.g. "flt ", "ioft", "sp78", "fpe2", "ui8 ", "{fds").
public struct SMCDataType: Sendable, Hashable, CustomStringConvertible {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public init?(_ string: String) {
        let utf8 = Array(string.utf8)
        guard utf8.count == 4 else { return nil }
        self.rawValue = (UInt32(utf8[0]) << 24)
            | (UInt32(utf8[1]) << 16)
            | (UInt32(utf8[2]) << 8)
            | UInt32(utf8[3])
    }

    public var stringValue: String {
        let bytes: [UInt8] = [
            UInt8((rawValue >> 24) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8(rawValue & 0xFF),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    public var description: String { stringValue }

    public static let flt  = SMCDataType("flt ")!
    public static let ioft = SMCDataType("ioft")!
    public static let ui8  = SMCDataType("ui8 ")!
    public static let ui16 = SMCDataType("ui16")!
    public static let ui32 = SMCDataType("ui32")!
    public static let ui64 = SMCDataType("ui64")!
    public static let si8  = SMCDataType("si8 ")!
    public static let si16 = SMCDataType("si16")!
    public static let si32 = SMCDataType("si32")!
    public static let si64 = SMCDataType("si64")!
    public static let flag = SMCDataType("flag")!
    public static let fds  = SMCDataType("{fds")!
    public static let ch8  = SMCDataType("ch8*")!
    public static let sp78 = SMCDataType("sp78")!
    public static let fpe2 = SMCDataType("fpe2")!
}

/// Metadata returned by SMC `READ_KEYINFO` (cmd 9).
public struct SMCKeyInfo: Sendable, Hashable {
    public let dataSize: UInt32
    public let dataType: SMCDataType
    public let dataAttributes: UInt8

    public init(dataSize: UInt32, dataType: SMCDataType, dataAttributes: UInt8) {
        self.dataSize = dataSize
        self.dataType = dataType
        self.dataAttributes = dataAttributes
    }
}

/// Decoded `{fds` fan description payload.
public struct SMCFanDescription: Sendable, Hashable {
    public let type: UInt8
    public let custom: UInt8
    public let id: String
    public let zone: UInt8
    public let location: UInt8

    public init(type: UInt8, custom: UInt8, id: String, zone: UInt8, location: UInt8) {
        self.type = type
        self.custom = custom
        self.id = id
        self.zone = zone
        self.location = location
    }
}

/// Errors emitted by `HardwareSMC`.
public enum SMCError: Error, Sendable, Equatable, CustomStringConvertible {
    case serviceNotFound
    case openFailed(Int32)
    case connectionClosed
    case invalidKey(String)
    case kernelCallFailed(Int32)
    case unexpectedOutputSize(Int)
    case keyNotFound(String)
    case notWritable(String)
    case smcError(key: String, code: UInt8)
    case codecError(String)

    public var description: String {
        switch self {
        case .serviceNotFound:
            return "AppleSMC IOKit service not found"
        case .openFailed(let kr):
            return "Failed to open AppleSMC connection (kern_return_t=\(kr))"
        case .connectionClosed:
            return "SMC connection is closed"
        case .invalidKey(let key):
            return "Invalid SMC key: '\(key)'"
        case .kernelCallFailed(let kr):
            return "IOConnectCallStructMethod failed (kern_return_t=\(kr))"
        case .unexpectedOutputSize(let size):
            return "Unexpected SMC output size: \(size) bytes (expected 80)"
        case .keyNotFound(let key):
            return "SMC key not found: '\(key)'"
        case .notWritable(let key):
            return "SMC key not writable or connection is read-only: '\(key)'"
        case .smcError(let key, let code):
            return "SMC error for key '\(key)': 0x\(String(code, radix: 16))"
        case .codecError(let message):
            return "SMC codec error: \(message)"
        }
    }
}
