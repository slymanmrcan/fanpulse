import Darwin
import FanControlHelperCore
import Foundation
import HardwareSMC
import HardwareSensors
import HelperXPC
import Security
import ThermalControlCore

/// Privileged root daemon (`SMAppService.daemon`) for adaptive fan control.
///
/// Security model (fail-closed):
/// - Must be configured with either:
///   - `--team-id <10-char-OU>` (or `FANPULSE_TEAM_ID`) for Developer ID pinning, OR
///   - `--client-cdhash <40-hex>` (or `FANPULSE_CLIENT_CDHASH`) for local ad-hoc pinning.
/// - Refuses to start with an unpinned or `identifier`-only requirement.
private func resolveClientSigningPolicy(arguments: [String], environment: [String: String]) throws -> CodeSigningPolicy {
    func argValue(_ flag: String) -> String? {
        guard let idx = arguments.firstIndex(of: flag), idx + 1 < arguments.count else {
            return nil
        }
        return arguments[idx + 1]
    }

    let bundleID = argValue("--client-bundle-id")
        ?? environment["FANPULSE_CLIENT_BUNDLE_ID"]
        ?? HelperXPCConstants.defaultAppBundleIdentifier

    if let teamID = argValue("--team-id") ?? environment["FANPULSE_TEAM_ID"], !teamID.isEmpty {
        let policy = CodeSigningPolicy.developerID(bundleIdentifier: bundleID, teamID: teamID)
        _ = try policy.requirementString()
        return policy
    }

    if let cdhash = argValue("--client-cdhash") ?? environment["FANPULSE_CLIENT_CDHASH"], !cdhash.isEmpty {
        let policy = CodeSigningPolicy.adHocPinned(bundleIdentifier: bundleID, cdhashHex: cdhash)
        _ = try policy.requirementString()
        return policy
    }

    if arguments.contains("--pin-enclosing-app") {
        let cdhash = try resolveEnclosingAppCDHash(expectedBundleID: bundleID)
        let policy = CodeSigningPolicy.adHocPinned(bundleIdentifier: bundleID, cdhashHex: cdhash)
        _ = try policy.requirementString()
        return policy
    }

    throw HelperXPCError.invalidCodeSigningRequirement(
        "Missing client pinning policy. Provide --team-id <OU>, --client-cdhash <40-hex>, or --pin-enclosing-app."
    )
}

/// Resolves and cryptographically validates the enclosing `.app` bundle's `cdhash`
/// when `FanControlHelper` is launched by `SMAppService.daemon` from
/// `<App>.app/Contents/Library/LaunchDaemons/FanControlHelper`.
private func resolveEnclosingAppCDHash(expectedBundleID: String) throws -> String {
    let rawExecURL = Bundle.main.executableURL
        ?? URL(fileURLWithPath: CommandLine.arguments[0])
    let execURL = rawExecURL.resolvingSymlinksInPath()
    // Contents/Library/LaunchDaemons/FanControlHelper -> 4 components up to <App>.app
    let appURL = execURL
        .deletingLastPathComponent() // LaunchDaemons
        .deletingLastPathComponent() // Library
        .deletingLastPathComponent() // Contents
        .deletingLastPathComponent() // MonitorApp.app

    guard appURL.pathExtension == "app" else {
        throw HelperXPCError.invalidCodeSigningRequirement(
            "Enclosing bundle at \(appURL.path) is not a .app bundle"
        )
    }

    var staticCode: SecStaticCode?
    let createStatus = SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode)
    guard createStatus == errSecSuccess, let code = staticCode else {
        throw HelperXPCError.invalidCodeSigningRequirement(
            "SecStaticCodeCreateWithPath failed with status \(createStatus)"
        )
    }

    let checkStatus = SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), nil)
    guard checkStatus == errSecSuccess else {
        throw HelperXPCError.invalidCodeSigningRequirement(
            "Enclosing app failed signature validation (status \(checkStatus))"
        )
    }

    var infoCF: CFDictionary?
    let infoStatus = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
    guard infoStatus == errSecSuccess,
          let info = infoCF as? [String: Any],
          let identifier = info[kSecCodeInfoIdentifier as String] as? String,
          identifier == expectedBundleID,
          let uniqueData = info[kSecCodeInfoUnique as String] as? Data,
          uniqueData.count == 20
    else {
        throw HelperXPCError.invalidCodeSigningRequirement(
            "Enclosing app signing info missing valid identifier '\(expectedBundleID)' or 20-byte cdhash"
        )
    }

    return uniqueData.map { String(format: "%02x", $0) }.joined()
}

private func runDaemon() -> Never {
    let args = CommandLine.arguments
    let env = ProcessInfo.processInfo.environment

    let machServiceName: String = {
        if let idx = args.firstIndex(of: "--mach-service"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return env["MAC_HARDWARE_MACH_SERVICE"] ?? HelperXPCConstants.machServiceName
    }()

    let clientPolicy: CodeSigningPolicy
    do {
        clientPolicy = try resolveClientSigningPolicy(arguments: args, environment: env)
    } catch {
        fputs("FanControlHelper: \(error)\n", stderr)
        exit(EX_USAGE)
    }

    let smcConnection: SMCConnection
    do {
        smcConnection = try SMCConnection(readOnly: false)
    } catch {
        fputs("FanControlHelper: Failed to open AppleSMC read-write connection: \(error)\n", stderr)
        exit(EX_OSERR)
    }

    let smcClient = SMCClient(transport: smcConnection)
    let sensorReader = HardwareSensorReader(smc: smcClient)
    let thermalSource = LiveThermalFloorTemperatureSource(reader: sensorReader)
    let handoff = FanHandoff(client: smcClient)

    let controller = HelperController(
        smcClient: smcClient,
        handoff: handoff,
        thermalSource: thermalSource,
        onWakeInvalidateSensors: {
            sensorReader.invalidateDiscovery()
        }
    )

    // 1. Clean up any orphaned manual fan locks left behind after a previous SIGKILL / crash.
    _ = controller.reconcileOnStartup()

    // 2. Start system sleep/wake observer.
    let powerObserver = SystemPowerObserver(
        onWillSleep: {
            _ = controller.handleSystemWillSleep()
        },
        onDidWake: {
            controller.handleSystemDidWake()
        }
    )
    _ = powerObserver.start()

    // 3. Start XPC Mach service listener with strict client code-signing pinning.
    let server: HelperXPCServer
    do {
        server = try HelperXPCServer(
            machServiceName: machServiceName,
            clientSigningPolicy: clientPolicy,
            controller: controller
        )
    } catch {
        fputs("FanControlHelper: Failed to initialize XPC listener: \(error)\n", stderr)
        powerObserver.stop()
        smcConnection.close()
        exit(EX_OSERR)
    }

    // 4. Install SIGTERM/SIGINT handler for guaranteed clean release to macOS automatic control.
    let signalGuard = SignalGuard()
    signalGuard.install { _ in
        _ = controller.terminate()
        server.invalidate()
        powerObserver.stop()
        smcConnection.close()
        exit(0)
    }

    controller.startBackgroundTimers()
    server.resume()

    dispatchMain()
}

runDaemon()
