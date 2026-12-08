import Foundation

/// Complete AppleSMC binary codec supporting:
/// - `flt ` (4B LE IEEE-754 float)
/// - `ioft` (8B LE 48.16 unsigned fixed-point)
/// - `fpXY` (2B BE unsigned fixed-point, X+Y = 16)
/// - `spXY` (2B BE signed two's-complement fixed-point, 1+X+Y = 16)
/// - `ui8 `, `ui16`, `ui32`, `ui64` (BE unsigned integers)
/// - `si8 `, `si16`, `si32`, `si64` (BE signed integers)
/// - `flag` (1B boolean)
/// - `{fds` (16B fan description struct)
/// - `ch8*` (ASCII / UTF-8 string)
public enum SMCCodec: Sendable {

    // MARK: - Numeric Decoding

    public static func decodeDouble(type: SMCDataType, bytes: [UInt8]) throws(SMCError) -> Double {
        let tag = type.stringValue

        switch type {
        case .flt:
            guard bytes.count >= 4 else {
                throw .codecError("flt requires 4 bytes, got \(bytes.count)")
            }
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let value = Double(Float(bitPattern: bits))
            guard value.isFinite else {
                throw .codecError("flt decoded non-finite value")
            }
            return value

        case .ioft:
            guard bytes.count >= 8 else {
                throw .codecError("ioft requires 8 bytes, got \(bytes.count)")
            }
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw |= UInt64(bytes[i]) << (UInt64(i) * 8)
            }
            return Double(raw) / 65536.0

        case .ui8:
            guard bytes.count >= 1 else {
                throw .codecError("ui8 requires 1 byte, got \(bytes.count)")
            }
            return Double(bytes[0])

        case .ui16:
            guard bytes.count >= 2 else {
                throw .codecError("ui16 requires 2 bytes, got \(bytes.count)")
            }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(raw)

        case .ui32:
            guard bytes.count >= 4 else {
                throw .codecError("ui32 requires 4 bytes, got \(bytes.count)")
            }
            let raw = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return Double(raw)

        case .ui64:
            guard bytes.count >= 8 else {
                throw .codecError("ui64 requires 8 bytes, got \(bytes.count)")
            }
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[i])
            }
            return Double(raw)

        case .si8:
            guard bytes.count >= 1 else {
                throw .codecError("si8 requires 1 byte, got \(bytes.count)")
            }
            return Double(Int8(bitPattern: bytes[0]))

        case .si16:
            guard bytes.count >= 2 else {
                throw .codecError("si16 requires 2 bytes, got \(bytes.count)")
            }
            let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
            return Double(Int16(bitPattern: raw))

        case .si32:
            guard bytes.count >= 4 else {
                throw .codecError("si32 requires 4 bytes, got \(bytes.count)")
            }
            let raw = (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            return Double(Int32(bitPattern: raw))

        case .si64:
            guard bytes.count >= 8 else {
                throw .codecError("si64 requires 8 bytes, got \(bytes.count)")
            }
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[i])
            }
            return Double(Int64(bitPattern: raw))

        case .flag:
            guard bytes.count >= 1 else {
                throw .codecError("flag requires 1 byte, got \(bytes.count)")
            }
            return bytes[0] != 0 ? 1.0 : 0.0

        default:
            if let (isSigned, fracBits) = parseFixedPointTag(tag) {
                guard bytes.count >= 2 else {
                    throw .codecError("\(tag) requires 2 bytes, got \(bytes.count)")
                }
                let raw = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
                let scale = Double(1 << fracBits)
                if isSigned {
                    return Double(Int16(bitPattern: raw)) / scale
                } else {
                    return Double(raw) / scale
                }
            }
            throw .codecError("Unsupported numeric SMC type: '\(tag)'")
        }
    }

    public static func decodeUInt(type: SMCDataType, bytes: [UInt8]) throws(SMCError) -> UInt64 {
        switch type {
        case .ui8, .flag:
            guard bytes.count >= 1 else {
                throw .codecError("\(type) requires 1 byte")
            }
            return UInt64(bytes[0])
        case .ui16:
            guard bytes.count >= 2 else {
                throw .codecError("ui16 requires 2 bytes")
            }
            return UInt64((UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
        case .ui32:
            guard bytes.count >= 4 else {
                throw .codecError("ui32 requires 4 bytes")
            }
            return UInt64(
                (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
            )
        case .ui64:
            guard bytes.count >= 8 else {
                throw .codecError("ui64 requires 8 bytes")
            }
            var raw: UInt64 = 0
            for i in 0..<8 {
                raw = (raw << 8) | UInt64(bytes[i])
            }
            return raw
        default:
            let doubleVal = try decodeDouble(type: type, bytes: bytes)
            guard doubleVal >= 0, doubleVal <= Double(UInt64.max) else {
                throw .codecError("Cannot convert \(doubleVal) to UInt64")
            }
            return UInt64(doubleVal.rounded())
        }
    }

    public static func decodeString(bytes: [UInt8]) -> String {
        let trimmed = bytes.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func decodeFanDescription(bytes: [UInt8]) throws(SMCError) -> SMCFanDescription {
        guard bytes.count >= 16 else {
            throw .codecError("{fds requires 16 bytes, got \(bytes.count)")
        }
        let typeByte = bytes[0]
        let customByte = bytes[1]
        let idBytes = Array(bytes[4..<16])
        let id = decodeString(bytes: idBytes)
        let zoneByte = bytes[2]
        let locationByte = bytes[3]
        return SMCFanDescription(
            type: typeByte,
            custom: customByte,
            id: id,
            zone: zoneByte,
            location: locationByte
        )
    }

    // MARK: - Numeric Encoding (with NaN and range validation)

    public static func encodeDouble(_ value: Double, as type: SMCDataType) throws(SMCError) -> [UInt8] {
        guard value.isFinite else {
            throw .codecError("Cannot encode non-finite value \(value) as '\(type)'")
        }

        let tag = type.stringValue

        switch type {
        case .flt:
            let f = Float(value)
            guard f.isFinite else {
                throw .codecError("Value \(value) overflows Float")
            }
            let bits = f.bitPattern
            return [
                UInt8(bits & 0xFF),
                UInt8((bits >> 8) & 0xFF),
                UInt8((bits >> 16) & 0xFF),
                UInt8((bits >> 24) & 0xFF),
            ]

        case .ioft:
            guard value >= 0 else {
                throw .codecError("Negative value \(value) cannot be encoded as ioft")
            }
            let scaled = (value * 65536.0).rounded()
            guard scaled >= 0, scaled <= Double(UInt64.max) else {
                throw .codecError("Value \(value) out of range for ioft")
            }
            let raw = UInt64(scaled)
            return (0..<8).map { UInt8((raw >> (UInt64($0) * 8)) & 0xFF) }

        case .ui8:
            let rounded = value.rounded()
            guard rounded >= 0, rounded <= Double(UInt8.max) else {
                throw .codecError("Value \(value) out of range for ui8")
            }
            return [UInt8(rounded)]

        case .ui16:
            let rounded = value.rounded()
            guard rounded >= 0, rounded <= Double(UInt16.max) else {
                throw .codecError("Value \(value) out of range for ui16")
            }
            let raw = UInt16(rounded)
            return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]

        case .ui32:
            let rounded = value.rounded()
            guard rounded >= 0, rounded <= Double(UInt32.max) else {
                throw .codecError("Value \(value) out of range for ui32")
            }
            let raw = UInt32(rounded)
            return [
                UInt8((raw >> 24) & 0xFF),
                UInt8((raw >> 16) & 0xFF),
                UInt8((raw >> 8) & 0xFF),
                UInt8(raw & 0xFF),
            ]

        case .flag:
            return [value != 0 ? 1 : 0]

        default:
            if let (isSigned, fracBits) = parseFixedPointTag(tag) {
                let scale = Double(1 << fracBits)
                let scaled = (value * scale).rounded()
                if isSigned {
                    guard scaled >= Double(Int16.min), scaled <= Double(Int16.max) else {
                        throw .codecError("Value \(value) out of range for \(tag)")
                    }
                    let raw = UInt16(bitPattern: Int16(scaled))
                    return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]
                } else {
                    guard scaled >= 0, scaled <= Double(UInt16.max) else {
                        throw .codecError("Value \(value) out of range for \(tag)")
                    }
                    let raw = UInt16(scaled)
                    return [UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)]
                }
            }
            throw .codecError("Unsupported SMC encode type: '\(tag)'")
        }
    }

    // MARK: - Helpers

    /// Parses `fpXY` (unsigned, X+Y=16) or `spXY` (signed, 1+X+Y=16).
    private static func parseFixedPointTag(_ tag: String) -> (isSigned: Bool, fracBits: Int)? {
        let chars = Array(tag.utf8)
        guard chars.count == 4, chars[1] == UInt8(ascii: "p") else { return nil }

        let isSigned: Bool
        if chars[0] == UInt8(ascii: "f") {
            isSigned = false
        } else if chars[0] == UInt8(ascii: "s") {
            isSigned = true
        } else {
            return nil
        }

        guard let x = hexDigit(chars[2]), let y = hexDigit(chars[3]) else { return nil }
        let expectedSum = isSigned ? 15 : 16
        guard x + y == expectedSum else { return nil }
        return (isSigned, y)
    }

    private static func hexDigit(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return Int(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return Int(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return Int(byte - UInt8(ascii: "A")) + 10
        default:
            return nil
        }
    }
}
