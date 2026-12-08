import Foundation

/// Mutual XPC code-signing pinning policy.
/// Never falls back to an `identifier`-only requirement (fail-closed).
public enum CodeSigningPolicy: Sendable, Equatable {
    /// Production Developer ID pinning:
    /// `anchor apple generic and identifier "<bundleID>" and certificate leaf[subject.OU] = "<TEAM_ID>"`
    case developerID(bundleIdentifier: String, teamID: String)

    /// Local development ad-hoc strict cdhash pinning:
    /// `identifier "<bundleID>" and cdhash H"<40-hex>"`
    case adHocPinned(bundleIdentifier: String, cdhashHex: String)

    /// Generates and validates the macOS designated requirement string suitable for
    /// `NSXPCConnection.setCodeSigningRequirement(_:)`.
    public func requirementString() throws(HelperXPCError) -> String {
        switch self {
        case .developerID(let bundleID, let teamID):
            try Self.validateBundleIdentifier(bundleID)
            try Self.validateTeamID(teamID)
            let req = #"anchor apple generic and identifier "\#(bundleID)" and certificate leaf[subject.OU] = "\#(teamID)""#
            try Self.validateRequirementString(req)
            return req

        case .adHocPinned(let bundleID, let cdhashHex):
            try Self.validateBundleIdentifier(bundleID)
            let normalizedHash = cdhashHex.lowercased()
            try Self.validateCDHashHex(normalizedHash)
            let req = #"identifier "\#(bundleID)" and cdhash H"\#(normalizedHash)""#
            try Self.validateRequirementString(req)
            return req
        }
    }

    /// Strict fail-closed parser/validator for a raw requirement string.
    /// Rejects injection tokens (`or`, `||`, `!`, comments, semicolons, newlines) and rejects
    /// weak `identifier`-only requirements that lack both Team ID and strict `cdhash` pinning.
    public static func validateRequirementString(_ requirement: String) throws(HelperXPCError) {
        let trimmed = requirement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw .invalidCodeSigningRequirement("Requirement string is empty")
        }

        // Reject control characters, newlines, comments, negation, or statement separators.
        let forbiddenSubstrings = ["\n", "\r", "\t", "||", "/*", "*/", ";", "!"]
        for bad in forbiddenSubstrings {
            if trimmed.contains(bad) {
                throw .invalidCodeSigningRequirement("Forbidden token '\(bad)' in requirement")
            }
        }

        // Reject logical OR (` or `) outside quotes to prevent bypass injection.
        let tokens = trimmed.split(separator: " ").map { $0.lowercased() }
        if tokens.contains("or") {
            throw .invalidCodeSigningRequirement("Logical 'or' is forbidden in strict pinning requirements")
        }

        // Match strictly against one of the two sanctioned canonical forms:
        // Form A (Developer ID):
        //   anchor apple generic and identifier "<bundleID>" and certificate leaf[subject.OU] = "<TEAM_ID>"
        // Form B (Ad-hoc cdhash):
        //   identifier "<bundleID>" and cdhash H"<40-hex>"
        if let devMatch = parseDeveloperIDRequirement(trimmed) {
            try validateBundleIdentifier(devMatch.bundleID)
            try validateTeamID(devMatch.teamID)
            return
        }

        if let adHocMatch = parseAdHocRequirement(trimmed) {
            try validateBundleIdentifier(adHocMatch.bundleID)
            try validateCDHashHex(adHocMatch.cdhash)
            return
        }

        throw .invalidCodeSigningRequirement(
            "Requirement must be strict Developer ID (anchor apple generic + identifier + subject.OU) or strict ad-hoc cdhash (identifier + cdhash H\"<40-hex>\")"
        )
    }

    // MARK: - Strict Token Validators

    public static func validateBundleIdentifier(_ bundleID: String) throws(HelperXPCError) {
        guard !bundleID.isEmpty, bundleID.count <= 255 else {
            throw .invalidCodeSigningRequirement("Invalid bundle identifier length")
        }
        guard bundleID.contains(".") else {
            throw .invalidCodeSigningRequirement("Bundle identifier must be reverse-DNS (contain '.')")
        }
        guard !bundleID.hasPrefix("."), !bundleID.hasSuffix("."), !bundleID.contains("..") else {
            throw .invalidCodeSigningRequirement("Malformed dots in bundle identifier '\(bundleID)'")
        }
        for scalar in bundleID.unicodeScalars {
            let isValid = (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)        // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)        // a-z
                || scalar == "." || scalar == "-"
            if !isValid {
                throw .invalidCodeSigningRequirement("Invalid character in bundle identifier '\(bundleID)'")
            }
        }
    }

    public static func validateTeamID(_ teamID: String) throws(HelperXPCError) {
        guard teamID.count == 10 else {
            throw .invalidCodeSigningRequirement("Apple Team ID must be exactly 10 characters")
        }
        for scalar in teamID.unicodeScalars {
            let isValid = (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)        // A-Z
            if !isValid {
                throw .invalidCodeSigningRequirement("Apple Team ID must be uppercase alphanumeric")
            }
        }
    }

    public static func validateCDHashHex(_ hex: String) throws(HelperXPCError) {
        guard hex.count == 40 else {
            throw .invalidCodeSigningRequirement("cdhash must be exactly 40 hexadecimal characters (SHA-1/truncated SHA-256)")
        }
        for scalar in hex.unicodeScalars {
            let isHex = (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
            if !isHex {
                throw .invalidCodeSigningRequirement("cdhash contains non-hexadecimal character")
            }
        }
    }

    // MARK: - Canonical Form Parsers

    private static func parseDeveloperIDRequirement(_ req: String) -> (bundleID: String, teamID: String)? {
        let prefix = #"anchor apple generic and identifier ""#
        let mid = #"" and certificate leaf[subject.OU] = ""#
        let suffix = #"""#

        guard req.hasPrefix(prefix), req.hasSuffix(suffix) else { return nil }
        let body = req.dropFirst(prefix.count).dropLast(suffix.count)
        guard let midRange = body.range(of: mid) else { return nil }

        let bundleID = String(body[..<midRange.lowerBound])
        let teamID = String(body[midRange.upperBound...])
        // Ensure no extra quotes snuck in
        guard !bundleID.contains("\""), !teamID.contains("\"") else { return nil }
        return (bundleID, teamID)
    }

    private static func parseAdHocRequirement(_ req: String) -> (bundleID: String, cdhash: String)? {
        let prefix = #"identifier ""#
        let mid = #"" and cdhash H""#
        let suffix = #"""#

        guard req.hasPrefix(prefix), req.hasSuffix(suffix) else { return nil }
        let body = req.dropFirst(prefix.count).dropLast(suffix.count)
        guard let midRange = body.range(of: mid) else { return nil }

        let bundleID = String(body[..<midRange.lowerBound])
        let cdhash = String(body[midRange.upperBound...])
        guard !bundleID.contains("\""), !cdhash.contains("\"") else { return nil }
        return (bundleID, cdhash)
    }
}

/// Explicit code-signing enforcement mode for XPC connections and listeners.
public enum CodeSigningMode: Sendable, Equatable {
    /// Production & local-signed mode: enforces `NSXPCConnection.setCodeSigningRequirement`.
    case enforced(CodeSigningPolicy)
    /// Explicitly disables code-signing pinning for in-process anonymous `NSXPCListener.anonymous()` tests ONLY.
    case insecureAnonymousTestingOnly

    public func resolvedRequirement() throws(HelperXPCError) -> String? {
        switch self {
        case .enforced(let policy):
            return try policy.requirementString()
        case .insecureAnonymousTestingOnly:
            return nil
        }
    }
}
