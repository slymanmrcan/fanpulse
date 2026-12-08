import CHardwarePrivate
import IOKit
import Synchronization

/// Thread-safe AppleSMC connection guarded by `Synchronization.Mutex`.
/// Defaults to `readOnly = true` to guarantee zero hardware writes in read-only tools.
public final class SMCConnection: SMCTransport, Sendable {
    private let connection: Mutex<io_connect_t>
    public let isReadOnly: Bool

    public init(readOnly: Bool = true) throws(SMCError) {
        self.isReadOnly = readOnly

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != IO_OBJECT_NULL else {
            throw .serviceNotFound
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == kIOReturnSuccess, conn != IO_OBJECT_NULL else {
            throw .openFailed(kr)
        }

        self.connection = Mutex(conn)
    }

    deinit {
        close()
    }

    public func close() {
        connection.withLock { conn in
            if conn != IO_OBJECT_NULL {
                IOServiceClose(conn)
                conn = IO_OBJECT_NULL
            }
        }
    }

    public func call(_ input: SMCParamStruct) throws(SMCError) -> SMCParamStruct {
        let keyName = SMCKey(rawValue: input.key).stringValue

        if isReadOnly && input.data8 == UInt8(HW_SMC_CMD_WRITE_BYTES) {
            throw .notWritable(keyName)
        }

        let structSize = MemoryLayout<SMCParamStruct>.size
        precondition(structSize == 80, "SMCParamStruct must be 80 bytes")

        let outcome: Result<SMCParamStruct, SMCError> = connection.withLock { conn in
            guard conn != IO_OBJECT_NULL else {
                return .failure(.connectionClosed)
            }

            var inStruct = input
            var outStruct = SMCParamStruct()
            var outSize = structSize

            let kr = IOConnectCallStructMethod(
                conn,
                UInt32(HW_SMC_KERNEL_INDEX),
                &inStruct,
                structSize,
                &outStruct,
                &outSize
            )

            guard kr == kIOReturnSuccess else {
                return .failure(.kernelCallFailed(kr))
            }
            guard outSize == structSize else {
                return .failure(.unexpectedOutputSize(outSize))
            }

            if outStruct.result != UInt8(HW_SMC_RESULT_SUCCESS) {
                switch outStruct.result {
                case UInt8(HW_SMC_RESULT_KEY_NOT_FOUND):
                    return .failure(.keyNotFound(keyName))
                case UInt8(HW_SMC_RESULT_NOT_WRITABLE):
                    return .failure(.notWritable(keyName))
                default:
                    return .failure(.smcError(key: keyName, code: outStruct.result))
                }
            }

            return .success(outStruct)
        }

        switch outcome {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }
}
