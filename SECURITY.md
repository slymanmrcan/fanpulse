# Security Policy

FanPulse interacts directly with Apple's System Management Controller (SMC) and optionally runs a privileged `SMAppService.daemon` helper to adjust fan speeds. Because hardware control carries elevated risk, security and thermal fail-safety are first-class design invariants.

## Supported Versions

| Version | Supported |
| ------- | --------- |
| `0.1.x` | Yes       |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

Instead, please use GitHub's **Private Vulnerability Reporting** ("Security" → "Report a vulnerability" in this repository). Include:

- A clear description of the vulnerability and potential impact (privilege escalation, XPC bypass, SMC write abuse, thermal safety bypass, etc.).
- Steps to reproduce or a minimal proof of concept.
- Your macOS version and Mac hardware model (`sysctl -n hw.model`).

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.

## Security & Safety Architecture

FanPulse enforces defense-in-depth across the UI app and privileged helper:

1. **Strict SMC Write Allowlist (`SMCClient.isAllowedWriteKey`)**:
   - The helper can **only** write to fan-control keys: `Ftst`, `FS! `, `F[0-9]Md`, `F[0-9]md`, and `F[0-9]Tg`.
   - Arbitrary SMC key writes are blocked at the client layer and are never exposed over XPC.
2. **Minimal Plain-Plist XPC Surface (`HelperXPC`)**:
   - Only `NSNumber`, `NSString`, and `NSDictionary` cross the XPC boundary (no custom `NSSecureCoding` object graphs).
   - Clients can only request target RPMs (`setFanTargets`), send heartbeats, restore automatic mode, or read helper state.
3. **Fail-Closed Mutual Code-Signing Pinning (`CodeSigningPolicy`)**:
   - Production builds pin both ends of the XPC channel with `anchor apple generic`, bundle identifier, and Developer ID Team ID (`certificate leaf[subject.OU]`).
   - Local ad-hoc builds pin strictly to the 40-hex `cdhash` of the enclosing `.app` / embedded helper.
   - Weak `identifier`-only requirements, logical `or` tokens, and malformed strings are rejected fail-closed.
4. **Independent Thermal Fail-Safety (`RootThermalFloor`, `SignalGuard`, `SystemPowerObserver`)**:
   - **15-second heartbeat watchdog**: If the UI app hangs or crashes, the helper automatically restores macOS automatic fan control (`F*Md = 0`, `Ftst = 0`).
   - **Root ThermalFloor**: If die temperature reaches **≥ 95 °C**, the root daemon overrides any user target to 100% max RPM until temperature drops below 90 °C; on 3 consecutive sensor read failures it falls back to macOS Auto.
   - **Sleep / Wake & Signals**: On `WillSleep`, `SIGTERM`, or `SIGINT`, active takeovers abort immediately and fans return to macOS automatic control.
   - **Zero Telemetry**: FanPulse makes no network connections and collects no analytics.
