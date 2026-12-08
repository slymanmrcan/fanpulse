import CHardwarePrivate
import Foundation
import Synchronization

/// High-level, thread-safe read-only SMC client with key-info caching and time-budgeted `#KEY` inventory.
public final class SMCClient: Sendable {
    private let transport: any SMCTransport
    private let keyInfoCache = Mutex<[UInt32: SMCKeyInfo]>([:])
    public let inventory: SMCKeyInventory

    public init(transport: any SMCTransport, inventory: SMCKeyInventory = SMCKeyInventory()) {
        self.transport = transport
        self.inventory = inventory
    }

    public func invalidateCaches() {
        keyInfoCache.withLock { $0.removeAll() }
        inventory.invalidate()
    }

    /// Reads total number of keys reported by `#KEY`.
    public func keyCount() throws(SMCError) -> Int {
        guard let key = SMCKey("#KEY") else {
            throw .invalidKey("#KEY")
        }
        let value = try readUInt(key: key)
        return Int(value)
    }

    /// Enumerates SMC keys using `READ_INDEX` within a time budget (default 100 ms).
    /// Populates `inventory` so subsequent lookups for missing keys short-circuit without kernel calls.
    @discardableResult
    public func enumerateKeys(budget: Duration = .milliseconds(100)) throws(SMCError) -> [SMCKey] {
        let total = try keyCount()
        guard total > 0 else {
            inventory.update(keys: [], isComplete: true, totalReported: 0)
            return []
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: budget)

        var discovered: [SMCKey] = []
        discovered.reserveCapacity(total)
        var completed = true

        for index in 0..<total {
            // Check budget every 32 keys to avoid clock syscall overhead on every iteration.
            if (index & 0x1F) == 0 && index > 0 && clock.now >= deadline {
                completed = false
                break
            }

            var input = SMCParamStruct()
            input.data8 = UInt8(HW_SMC_CMD_READ_INDEX)
            input.data32 = UInt32(index)

            do {
                let output = try transport.call(input)
                if output.key != 0 {
                    discovered.append(SMCKey(rawValue: output.key))
                }
            } catch {
                // Skip individual unreadable index entries without aborting discovery.
                continue
            }
        }

        inventory.update(keys: Set(discovered), isComplete: completed, totalReported: total)
        return discovered
    }

    /// Fetches and caches `SMCKeyInfo` for a key.
    /// Set `bypassInventory: true` for control keys (such as `Ftst`) that may not appear in `#KEY` enumeration.
    public func keyInfo(for key: SMCKey, bypassInventory: Bool = false) throws(SMCError) -> SMCKeyInfo {
        if let cached = keyInfoCache.withLock({ $0[key.rawValue] }) {
            return cached
        }

        if !bypassInventory, let exists = inventory.contains(key), !exists {
            throw .keyNotFound(key.stringValue)
        }

        var input = SMCParamStruct()
        input.key = key.rawValue
        input.data8 = UInt8(HW_SMC_CMD_READ_KEYINFO)

        let output = try transport.call(input)
        let info = SMCKeyInfo(
            dataSize: output.keyInfo.dataSize,
            dataType: SMCDataType(rawValue: output.keyInfo.dataType),
            dataAttributes: output.keyInfo.dataAttributes
        )

        keyInfoCache.withLock { $0[key.rawValue] = info }
        return info
    }

    /// Reads raw bytes for an SMC key along with its metadata.
    public func readRaw(key: SMCKey, bypassInventory: Bool = false) throws(SMCError) -> (info: SMCKeyInfo, bytes: [UInt8]) {
        let info = try keyInfo(for: key, bypassInventory: bypassInventory)
        let byteCount = min(Int(info.dataSize), 32)
        guard byteCount > 0 else {
            return (info, [])
        }

        var input = SMCParamStruct()
        input.key = key.rawValue
        input.keyInfo.dataSize = info.dataSize
        input.data8 = UInt8(HW_SMC_CMD_READ_BYTES)

        let output = try transport.call(input)
        let bytes: [UInt8] = withUnsafeBytes(of: output.bytes) { rawBuf in
            Array(rawBuf.prefix(byteCount))
        }
        return (info, bytes)
    }

    public func readDouble(key: SMCKey, bypassInventory: Bool = false) throws(SMCError) -> Double {
        let (info, bytes) = try readRaw(key: key, bypassInventory: bypassInventory)
        return try SMCCodec.decodeDouble(type: info.dataType, bytes: bytes)
    }

    public func readDouble(key keyString: String, bypassInventory: Bool = false) throws(SMCError) -> Double {
        guard let key = SMCKey(keyString) else {
            throw .invalidKey(keyString)
        }
        return try readDouble(key: key, bypassInventory: bypassInventory)
    }

    public func readUInt(key: SMCKey, bypassInventory: Bool = false) throws(SMCError) -> UInt64 {
        let (info, bytes) = try readRaw(key: key, bypassInventory: bypassInventory)
        return try SMCCodec.decodeUInt(type: info.dataType, bytes: bytes)
    }

    public func readUInt(key keyString: String, bypassInventory: Bool = false) throws(SMCError) -> UInt64 {
        guard let key = SMCKey(keyString) else {
            throw .invalidKey(keyString)
        }
        return try readUInt(key: key, bypassInventory: bypassInventory)
    }

    // MARK: - Write Operations (rejected by read-only transports & restricted to fan control keys)

    /// Hardcoded safety allowlist for SMC writes: ONLY fan control keys may ever be written.
    /// Allowed keys:
    /// - `Ftst` (Apple Silicon M1–M4 thermal unlock)
    /// - `FS! ` (Intel manual fan bitmask)
    /// - `F<0-9>Md` / `F<0-9>md` (Apple Silicon fan mode)
    /// - `F<0-9>Tg` (Fan target RPM)
    public static func isAllowedWriteKey(_ key: SMCKey) -> Bool {
        let name = key.stringValue
        if name == "Ftst" || name == "FS! " {
            return true
        }
        let bytes = Array(name.utf8)
        guard bytes.count == 4,
              bytes[0] == UInt8(ascii: "F"),
              bytes[1] >= UInt8(ascii: "0"), bytes[1] <= UInt8(ascii: "9")
        else {
            return false
        }
        let suffix = (bytes[2], bytes[3])
        return suffix == (UInt8(ascii: "M"), UInt8(ascii: "d"))
            || suffix == (UInt8(ascii: "m"), UInt8(ascii: "d"))
            || suffix == (UInt8(ascii: "T"), UInt8(ascii: "g"))
    }

    /// Writes raw bytes to an SMC key. Enforces the fan-control key allowlist and validates `keyInfo.dataSize`.
    public func writeRaw(key: SMCKey, bytes: [UInt8], bypassInventory: Bool = true) throws(SMCError) {
        guard Self.isAllowedWriteKey(key) else {
            throw .notWritable(key.stringValue)
        }
        let info = try keyInfo(for: key, bypassInventory: bypassInventory)
        let expectedSize = Int(info.dataSize)
        guard expectedSize > 0, expectedSize <= 32 else {
            throw .codecError("Invalid SMC dataSize \(expectedSize) for key '\(key)'")
        }
        guard bytes.count == expectedSize else {
            throw .codecError("Key '\(key)' expects \(expectedSize) bytes, got \(bytes.count)")
        }

        var input = SMCParamStruct()
        input.key = key.rawValue
        input.keyInfo.dataSize = info.dataSize
        input.data8 = UInt8(HW_SMC_CMD_WRITE_BYTES)
        withUnsafeMutableBytes(of: &input.bytes) { rawBuf in
            for i in 0..<bytes.count {
                rawBuf[i] = bytes[i]
            }
        }

        _ = try transport.call(input)
    }

    /// Encodes and writes a numeric value using the key's declared SMC data type.
    public func writeDouble(key: SMCKey, value: Double, bypassInventory: Bool = true) throws(SMCError) {
        let info = try keyInfo(for: key, bypassInventory: bypassInventory)
        let encoded = try SMCCodec.encodeDouble(value, as: info.dataType)
        try writeRaw(key: key, bytes: encoded, bypassInventory: bypassInventory)
    }

    public func writeDouble(key keyString: String, value: Double, bypassInventory: Bool = true) throws(SMCError) {
        guard let key = SMCKey(keyString) else {
            throw .invalidKey(keyString)
        }
        try writeDouble(key: key, value: value, bypassInventory: bypassInventory)
    }

    public func writeUInt(key: SMCKey, value: UInt64, bypassInventory: Bool = true) throws(SMCError) {
        try writeDouble(key: key, value: Double(value), bypassInventory: bypassInventory)
    }

    public func writeUInt(key keyString: String, value: UInt64, bypassInventory: Bool = true) throws(SMCError) {
        guard let key = SMCKey(keyString) else {
            throw .invalidKey(keyString)
        }
        try writeUInt(key: key, value: value, bypassInventory: bypassInventory)
    }

    public func readString(key: SMCKey) throws(SMCError) -> String {
        let (_, bytes) = try readRaw(key: key)
        return SMCCodec.decodeString(bytes: bytes)
    }

    public func readFanDescription(key: SMCKey) throws(SMCError) -> SMCFanDescription {
        let (_, bytes) = try readRaw(key: key)
        return try SMCCodec.decodeFanDescription(bytes: bytes)
    }

    /// Returns true if the key exists and has a non-zero dataSize.
    public func hasKey(_ key: SMCKey) -> Bool {
        if let exists = inventory.contains(key) {
            return exists
        }
        guard let info = try? keyInfo(for: key) else {
            return false
        }
        return info.dataSize > 0
    }
}
