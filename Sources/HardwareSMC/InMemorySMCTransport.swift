import CHardwarePrivate
import Synchronization

/// Deterministic, thread-safe in-memory SMC transport for hardware-free unit tests and simulations.
public final class InMemorySMCTransport: SMCTransport, Sendable {
    public struct Entry: Sendable {
        public var type: SMCDataType
        public var bytes: [UInt8]
        public var attributes: UInt8

        public init(type: SMCDataType, bytes: [UInt8], attributes: UInt8 = 0xC0) {
            self.type = type
            self.bytes = bytes
            self.attributes = attributes
        }
    }

    public struct WriteRecord: Sendable, Equatable {
        public let key: String
        public let bytes: [UInt8]

        public init(key: String, bytes: [UInt8]) {
            self.key = key
            self.bytes = bytes
        }
    }

    /// Outcome returned by a write interceptor installed on `InMemorySMCTransport`.
    public enum WriteInterceptorAction: Sendable {
        /// Accept and store the written bytes normally.
        case accept
        /// Succeed at SMC layer, but store custom bytes (e.g., thermalmonitord overriding mode back to 0 or 3).
        case storeCustom([UInt8])
        /// Reject the write with the given `SMCError`.
        case reject(SMCError)
    }

    public typealias WriteInterceptor = @Sendable (String, [UInt8], inout [UInt32: Entry]) -> WriteInterceptorAction

    private struct State: Sendable {
        var entries: [UInt32: Entry] = [:]
        var orderedKeys: [UInt32] = []
        var callCount: Int = 0
        var closed: Bool = false
        var allowWrites: Bool = true
        var writeLog: [WriteRecord] = []
        var writeInterceptor: WriteInterceptor? = nil
    }

    private let state = Mutex(State())

    public init(allowWrites: Bool = true) {
        state.withLock { $0.allowWrites = allowWrites }
    }

    public func setWriteInterceptor(_ interceptor: WriteInterceptor?) {
        state.withLock { $0.writeInterceptor = interceptor }
    }

    public var writeLog: [WriteRecord] {
        state.withLock { $0.writeLog }
    }

    public func clearWriteLog() {
        state.withLock { $0.writeLog.removeAll() }
    }

    public func set(key keyString: String, type: SMCDataType, bytes: [UInt8], attributes: UInt8 = 0xC0) {
        guard let key = SMCKey(keyString) else { return }
        set(key: key, type: type, bytes: bytes, attributes: attributes)
    }

    public func set(key: SMCKey, type: SMCDataType, bytes: [UInt8], attributes: UInt8 = 0xC0) {
        state.withLock { s in
            if s.entries[key.rawValue] == nil {
                s.orderedKeys.append(key.rawValue)
            }
            s.entries[key.rawValue] = Entry(type: type, bytes: bytes, attributes: attributes)
        }
    }

    public func setDouble(key keyString: String, type: SMCDataType, value: Double) {
        guard let encoded = try? SMCCodec.encodeDouble(value, as: type) else { return }
        set(key: keyString, type: type, bytes: encoded)
    }

    public var totalCalls: Int {
        state.withLock { $0.callCount }
    }

    public func resetCallCount() {
        state.withLock { $0.callCount = 0 }
    }

    public func close() {
        state.withLock { $0.closed = true }
    }

    public func call(_ input: SMCParamStruct) throws(SMCError) -> SMCParamStruct {
        let result: Result<SMCParamStruct, SMCError> = state.withLock { s in
            guard !s.closed else {
                return .failure(.connectionClosed)
            }
            s.callCount += 1

            var out = SMCParamStruct()
            out.key = input.key

            switch input.data8 {
            case UInt8(HW_SMC_CMD_READ_INDEX):
                let idx = Int(input.data32)
                guard idx >= 0 && idx < s.orderedKeys.count else {
                    return .failure(.keyNotFound("index:\(idx)"))
                }
                out.key = s.orderedKeys[idx]
                out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                return .success(out)

            case UInt8(HW_SMC_CMD_READ_KEYINFO):
                if input.key == SMCKey("#KEY")!.rawValue {
                    out.keyInfo.dataSize = 4
                    out.keyInfo.dataType = SMCDataType.ui32.rawValue
                    out.keyInfo.dataAttributes = 0x80
                    out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                    return .success(out)
                }
                guard let entry = s.entries[input.key] else {
                    return .failure(.keyNotFound(SMCKey(rawValue: input.key).stringValue))
                }
                out.keyInfo.dataSize = UInt32(entry.bytes.count)
                out.keyInfo.dataType = entry.type.rawValue
                out.keyInfo.dataAttributes = entry.attributes
                out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                return .success(out)

            case UInt8(HW_SMC_CMD_READ_BYTES):
                if input.key == SMCKey("#KEY")!.rawValue {
                    let count = UInt32(s.orderedKeys.count)
                    let countBytes: [UInt8] = [
                        UInt8((count >> 24) & 0xFF),
                        UInt8((count >> 16) & 0xFF),
                        UInt8((count >> 8) & 0xFF),
                        UInt8(count & 0xFF),
                    ]
                    Self.copyBytes(countBytes, into: &out.bytes)
                    out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                    return .success(out)
                }
                guard let entry = s.entries[input.key] else {
                    return .failure(.keyNotFound(SMCKey(rawValue: input.key).stringValue))
                }
                Self.copyBytes(entry.bytes, into: &out.bytes)
                out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                return .success(out)

            case UInt8(HW_SMC_CMD_WRITE_BYTES):
                let keyName = SMCKey(rawValue: input.key).stringValue
                guard s.allowWrites else {
                    return .failure(.notWritable(keyName))
                }
                guard var entry = s.entries[input.key] else {
                    return .failure(.keyNotFound(keyName))
                }
                let byteCount = min(Int(input.keyInfo.dataSize), 32)
                let writtenBytes: [UInt8] = withUnsafeBytes(of: input.bytes) { rawBuf in
                    Array(rawBuf.prefix(byteCount))
                }
                s.writeLog.append(WriteRecord(key: keyName, bytes: writtenBytes))

                if let interceptor = s.writeInterceptor {
                    switch interceptor(keyName, writtenBytes, &s.entries) {
                    case .accept:
                        entry.bytes = writtenBytes
                        s.entries[input.key] = entry
                    case .storeCustom(let customBytes):
                        entry.bytes = customBytes
                        s.entries[input.key] = entry
                    case .reject(let error):
                        return .failure(error)
                    }
                } else {
                    entry.bytes = writtenBytes
                    s.entries[input.key] = entry
                }
                out.result = UInt8(HW_SMC_RESULT_SUCCESS)
                return .success(out)

            default:
                return .failure(.notWritable(SMCKey(rawValue: input.key).stringValue))
            }
        }

        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }

    private static func copyBytes(_ src: [UInt8], into dst: inout (
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
    )) {
        withUnsafeMutableBytes(of: &dst) { rawBuf in
            let count = min(src.count, rawBuf.count)
            for i in 0..<count {
                rawBuf[i] = src[i]
            }
        }
    }
}
