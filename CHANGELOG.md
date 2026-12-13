# Changelog

All notable changes to **FanPulse** will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- The Processes tab shows the five busiest apps and keeps the last 20 temperature peaks at or above 80 °C with concurrent CPU usage on this Mac.
- Remember the selected profile across restarts. Locking the screen or switching users temporarily returns control to macOS. The selected profile resumes when the console session is active and unlocked.
- Compare each fan's measured RPM with its last confirmed target. Sustained deviations select Silent and show a menu bar warning. Live view shows measured and target RPM per fan.

### Fixed
- Keep legacy Silent preferences under macOS control until the user explicitly selects a profile. Discard client targets on sleep and resume only emergency cooling until a new command arrives.
- Check battery and storage temperatures in background Silent mode. Show high temperature alerts even when fan telemetry is absent or invalid.
- Limit new process samples to the current account. Preserve separate heat events in a single CPU sample and record temperatures before waiting for helper replies.
- Silent ramps from 70 °C to maximum at 85 °C and returns control to macOS below 67 °C. It verifies fan modes, retries an interrupted handoff and warns about unconfirmed cooling.
- Retry failed emergency fan commands and incomplete startup checks. Verify fan modes and `Ftst` before reporting automatic control.
- Release stale holds on missing fan telemetry or invalid maximum RPM. Report only targets acknowledged by the helper.
- Verify the staged local app, helper signatures and pinned helper CDHash before changing the privileged service. See the [Turkish verification report](docs/SAFETY-FIXES.tr.md).

## [0.1.0] - 2026-12-08

### Added
- **Read-only Hardware Telemetry (`HardwareSMC`, `HardwareSensors`, `LoadSampler`)**: Dynamic `#KEY` inventory, M1–M6 & Intel sensor catalog, M4 die outlier filtering, IOHID temperature fallback, and CPU/GPU load sampling.
- **Hybrid Proactive Thermal Engine (`ThermalControlCore`)**: Asymmetric EMA smoothing, PCHIP & linear fan curves, sustained CPU/GPU load feedforward, `dT/dt` rapid-rise boost, stabilizer with cooldown hold, and multi-generation fan handoff (Apple Silicon M1–M5 & Intel).
- **Privileged Helper Daemon (`HelperXPC`, `FanControlHelper`)**: `SMAppService.daemon` root helper with strict SMC write allowlist, fail-closed mutual code-signing pinning, 15s heartbeat watchdog, independent root `ThermalFloor` (≥ 95 °C emergency max), sleep/wake handling, and clean signal rollback.
- **Menu Bar App (`FanPulse.app`)**: Lightweight SwiftUI + AppKit popover (`~0.14%` idle CPU, `~7.7 MB` RSS), live Canvas sparklines, draggable curve editor, one-click profiles (`Silent`, `Balanced`, `Aggressive / Build`, `Custom`, `Manual`), live English / Turkish language switcher, and single-instance launch guard.
- **Diagnostic CLI (`fanpulse-probe`)**: Strictly read-only CLI supporting `--json`, `--summary`, `--version`, and `--help`.
- **Packaging & Automation**: Dynamic `VERSION`-driven `scripts/bundle-app.sh`, custom `FanPulse.icns` app icon, `Makefile`, GitHub Actions CI & Release workflows, and open-source documentation.
