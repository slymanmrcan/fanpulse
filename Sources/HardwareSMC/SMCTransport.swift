import CHardwarePrivate

/// Low-level transport abstraction over AppleSMC `IOConnectCallStructMethod`.
/// Enables 100% hardware-free unit tests using an in-memory mock transport.
public protocol SMCTransport: Sendable {
    func call(_ input: SMCParamStruct) throws(SMCError) -> SMCParamStruct
    func close()
}
