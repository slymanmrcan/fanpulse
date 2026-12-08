import CHardwarePrivate
import Foundation
import Testing
@testable import HardwareSMC

@Suite("HardwareSMC Tests")
struct HardwareSMCTests {

    @Test("SMCParamStruct ABI size is exactly 80 bytes")
    func structSizeIs80Bytes() {
        #expect(MemoryLayout<SMCParamStruct>.size == 80)
    }

    @Test("SMCKey round-trip and validation")
    func smcKeyValidation() {
        let key = SMCKey("Tp09")
        #expect(key != nil)
        #expect(key?.stringValue == "Tp09")
        #expect(SMCKey("ABC") == nil)
        #expect(SMCKey("ABCDE") == nil)
    }

    @Test("SMCCodec decodes flt (4B LE) and rejects NaN")
    func codecFlt() throws {
        let encoded = try SMCCodec.encodeDouble(62.5, as: .flt)
        #expect(encoded.count == 4)
        let decoded = try SMCCodec.decodeDouble(type: .flt, bytes: encoded)
        #expect(abs(decoded - 62.5) < 0.0001)

        // NaN bits (0x7FC00000 LE)
        #expect(throws: SMCError.self) {
            _ = try SMCCodec.decodeDouble(type: .flt, bytes: [0x00, 0x00, 0xC0, 0x7F])
        }
        #expect(throws: SMCError.self) {
            _ = try SMCCodec.encodeDouble(.nan, as: .flt)
        }
    }

    @Test("SMCCodec decodes ioft (8B LE 48.16 fixed-point)")
    func codecIoft() throws {
        // 33.5 * 65536 = 2195456 = 0x00218000 -> LE: [0x00, 0x80, 0x21, 0x00, 0, 0, 0, 0]
        let bytes: [UInt8] = [0x00, 0x80, 0x21, 0x00, 0x00, 0x00, 0x00, 0x00]
        let decoded = try SMCCodec.decodeDouble(type: .ioft, bytes: bytes)
        #expect(abs(decoded - 33.5) < 0.0001)

        let roundTrip = try SMCCodec.encodeDouble(47.25, as: .ioft)
        let decoded2 = try SMCCodec.decodeDouble(type: .ioft, bytes: roundTrip)
        #expect(abs(decoded2 - 47.25) < 0.0001)
    }

    @Test("SMCCodec decodes signed spXY with two's complement (negative temps work)")
    func codecSignedSpXY() throws {
        // sp78: -5.5 °C -> -5.5 * 256 = -1408 = 0xFA80 (BE)
        let negBytes: [UInt8] = [0xFA, 0x80]
        let neg = try SMCCodec.decodeDouble(type: .sp78, bytes: negBytes)
        #expect(abs(neg - (-5.5)) < 0.001)

        // sp78: +42.25 °C -> 42.25 * 256 = 10816 = 0x2A40 (BE)
        let posBytes: [UInt8] = [0x2A, 0x40]
        let pos = try SMCCodec.decodeDouble(type: .sp78, bytes: posBytes)
        #expect(abs(pos - 42.25) < 0.001)

        // Round-trip negative sp78
        let encoded = try SMCCodec.encodeDouble(-12.75, as: .sp78)
        let decoded = try SMCCodec.decodeDouble(type: .sp78, bytes: encoded)
        #expect(abs(decoded - (-12.75)) < 0.001)
    }

    @Test("SMCCodec decodes unsigned fpXY (fpe2 RPM)")
    func codecUnsignedFpXY() throws {
        // fpe2: 14 integer bits, 2 fractional bits (scale = 4). 2400 RPM -> 9600 = 0x2580 (BE)
        let bytes: [UInt8] = [0x25, 0x80]
        let rpm = try SMCCodec.decodeDouble(type: .fpe2, bytes: bytes)
        #expect(abs(rpm - 2400.0) < 0.001)

        let encoded = try SMCCodec.encodeDouble(3500.5, as: .fpe2)
        let decoded = try SMCCodec.decodeDouble(type: .fpe2, bytes: encoded)
        #expect(abs(decoded - 3500.5) < 0.001)
    }

    @Test("SMCCodec decodes integers, flag, and {fds fan description")
    func codecMiscTypes() throws {
        #expect(try SMCCodec.decodeUInt(type: .ui8, bytes: [2]) == 2)
        #expect(try SMCCodec.decodeUInt(type: .ui16, bytes: [0x01, 0x00]) == 256)
        #expect(try SMCCodec.decodeDouble(type: .si8, bytes: [0xFB]) == -5.0)
        #expect(try SMCCodec.decodeDouble(type: .flag, bytes: [1]) == 1.0)
        #expect(try SMCCodec.decodeDouble(type: .flag, bytes: [0]) == 0.0)

        var fdsBytes = [UInt8](repeating: 0, count: 16)
        fdsBytes[0] = 1
        fdsBytes[1] = 0
        fdsBytes[2] = 2
        fdsBytes[3] = 3
        let label = Array("Exhaust     ".utf8)
        for i in 0..<12 { fdsBytes[4 + i] = label[i] }

        let fds = try SMCCodec.decodeFanDescription(bytes: fdsBytes)
        #expect(fds.id == "Exhaust")
        #expect(fds.type == 1)
        #expect(fds.zone == 2)
        #expect(fds.location == 3)
    }

    @Test("SMCClient enumerates #KEY into inventory and short-circuits missing keys")
    func clientInventoryShortCircuit() throws {
        let mock = InMemorySMCTransport()
        mock.setDouble(key: "FNum", type: .ui8, value: 1)
        mock.setDouble(key: "F0Ac", type: .flt, value: 1200.0)
        mock.setDouble(key: "Tp09", type: .flt, value: 54.5)

        let client = SMCClient(transport: mock)
        let keys = try client.enumerateKeys(budget: .milliseconds(100))
        #expect(keys.count == 3)
        #expect(client.inventory.snapshot()?.isComplete == true)

        // Read existing key (caches keyInfo)
        let temp = try client.readDouble(key: "Tp09")
        #expect(abs(temp - 54.5) < 0.01)

        // Missing key should NOT hit transport because inventory is complete
        mock.resetCallCount()
        #expect(throws: SMCError.keyNotFound("ZZZZ")) {
            _ = try client.readDouble(key: "ZZZZ")
        }
        #expect(mock.totalCalls == 0)

        // Invalidating caches clears inventory
        client.invalidateCaches()
        #expect(client.inventory.snapshot() == nil)
    }

    @Test("SMCClient enforces fan-key write allowlist and blocks non-fan writes")
    func clientWriteAllowlist() throws {
        let mock = InMemorySMCTransport(allowWrites: true)
        mock.set(key: "Ftst", type: .ui8, bytes: [0])
        mock.set(key: "F0Md", type: .ui8, bytes: [0])
        mock.set(key: "F0md", type: .ui8, bytes: [0])
        mock.setDouble(key: "F0Tg", type: .flt, value: 1200.0)
        mock.set(key: "FS! ", type: .ui16, bytes: [0, 0])
        mock.set(key: "BCLM", type: .ui8, bytes: [80])
        mock.set(key: "CH0B", type: .ui8, bytes: [0])
        mock.setDouble(key: "Tp09", type: .flt, value: 50.0)
        mock.setDouble(key: "F0Ac", type: .flt, value: 1200.0)

        let client = SMCClient(transport: mock)

        // Allowed fan control keys succeed
        try client.writeUInt(key: "Ftst", value: 1)
        try client.writeUInt(key: "F0Md", value: 1)
        try client.writeUInt(key: "F0md", value: 1)
        try client.writeDouble(key: "F0Tg", value: 2500.0)
        try client.writeUInt(key: "FS! ", value: 1)

        // Non-fan or read-only fan telemetry keys MUST be blocked
        for forbidden in ["BCLM", "CH0B", "Tp09", "F0Ac"] {
            #expect(throws: SMCError.notWritable(forbidden)) {
                try client.writeUInt(key: forbidden, value: 1)
            }
        }
    }
}
