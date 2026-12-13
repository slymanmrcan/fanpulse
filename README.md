<p align="center">
  <img src="assets/AppIcon-1024.png" alt="FanPulse Icon" width="112" height="112" />
</p>

<h1 align="center">FanPulse</h1>

<p align="center">
  <strong>Native, lightweight, zero-telemetry thermal monitor &amp; load-aware adaptive fan controller for macOS.</strong>
</p>

<p align="center">
  <a href="README.md">English</a> · <a href="README.tr.md">Türkçe</a>
</p>

<p align="center">
  <img alt="Platform" src="https://img.shields.io/badge/macOS-15%2B%20(Sequoia)-000000?logo=apple" />
  <img alt="Swift" src="https://img.shields.io/badge/Swift-6.0%20Strict%20Concurrency-F05138?logo=swift&logoColor=white" />
  <img alt="Dependencies" src="https://img.shields.io/badge/Dependencies-0-2ea44f" />
  <img alt="License" src="https://img.shields.io/badge/License-MIT-blue.svg" />
</p>

---

## Why FanPulse?

Apple Silicon Macs prioritize acoustics and often keep fans near idle (`~1000 RPM`) even during heavy compilation or GPU workloads until die temperatures spike above 85–90 °C.

**FanPulse** is built from scratch in **Swift 6** with **zero external dependencies** to give you:

- **Proactive, Load-Aware Cooling**: Reacts to sustained CPU/GPU load (`LoadFeedforward`) and rapid temperature rise (`dT/dt`) *before* thermal throttling hits, with asymmetric smoothing and cooldown holds to prevent fan hunting.
- **Ultra-Low Footprint**: Verified on Apple M4 (`Mac16,10`) at **0.14% idle CPU**, **7.7 MB RSS**, and **84 KB** bounded `RingBuffer` history — pausing UI redraws completely when the popover is hidden.
- **Defense-in-Depth Safety**: Privilege separation via `SMAppService.daemon`, strict SMC write allowlist, fail-closed mutual XPC code-signing pinning, a 15-second heartbeat watchdog, and an independent root `ThermalFloor` (≥ 95 °C emergency max).
- **Offline & Bilingual**: Zero network calls, zero analytics, and instant in-app **English / Türkçe** switching (plus automatic macOS system language detection).

---

## Screenshots

<table>
  <tr>
    <td align="center"><img src="docs/screenshots/live-dark.png" alt="FanPulse Live Telemetry" width="270" /><br /><sub><strong>Live Telemetry</strong> — Sparklines &amp; sensor summary</sub></td>
    <td align="center"><img src="docs/screenshots/curve-dark.png" alt="FanPulse Curve Editor" width="270" /><br /><sub><strong>Curve Editor</strong> — PCHIP / Linear &amp; feedforward</sub></td>
    <td align="center"><img src="docs/screenshots/settings-dark.png" alt="FanPulse Settings" width="270" /><br /><sub><strong>Settings</strong> — EN/TR switcher, polling &amp; helper</sub></td>
  </tr>
</table>

---

## Key Features

- **Processes** shows the five busiest apps owned by your account every five seconds, with CPU as a share of total capacity, summed resident memory and the busiest PID per group.
  - Sampling continues while the screen is locked and FanPulse is running. Each continuous period at or above 80 °C contributes one peak. Only the latest 20 peaks, timestamps, app names and CPU shares are saved locally in `~/Library/Logs/FanPulse/Activity/peaks.json`. Sampling never reads arguments or environment variables.
  - Expand a peak to view concurrent CPU usage. Short processes can end between samples and CPU usage alone cannot establish what caused a temperature spike.
- **5 One-Click Profiles**:
  - FanPulse remembers your selection across launches. Locking the screen or switching users temporarily returns control to macOS. Your profile resumes when your session is active and unlocked. A sustained fan speed mismatch suspends control until you select a profile again.
  - `Silent` — Starts with macOS Auto below 70 °C. When the hottest CPU or GPU sensor reaches 70 °C, the target ramps linearly from 15% of the available RPM range to maximum at 85 °C. Below 67 °C, control returns to macOS. A warning appears if the helper cannot confirm the target.
  - `Balanced` — Mildly proactive curve (62 °C ramp, 90 °C 100%).
  - `Aggressive / Build` — Pre-spins fans when sustained CPU/GPU load exceeds 55% for 4s, hits 100% at 84 °C, holds 15s cooldown.
  - `Custom` — Draggable **PCHIP** (monotone cubic) or **Linear** curve editor + feedforward, `dT/dt`, and cooldown tuning.
  - `Manual` — Fixed target RPM per fan with active thermal safety floor.
- **Hardware Telemetry (`HardwareSMC` + `HardwareSensors`)**:
  - Dynamic `#KEY` SMC inventory discovery (~9 ms on M4) + M1–M6 & Intel sensor catalog.
  - IOHID temperature fallback for SSD/NAND and outlier filtering (`< 10 °C` die artifacts).
- **Read-Only Diagnostic CLI (`fanpulse-probe`)**:
  - Inspect SMC inventory, fans, temperatures, and CPU/GPU load safely without root privileges (`--json`, `--summary`, `--version`, `--help`).

---

## Security & Fail-Safe Model

FanPulse attempts to return fan control to macOS after a failure. It cannot confirm the handoff if the hardware stops responding.

| Layer | Protection |
| :--- | :--- |
| **SMC Write Allowlist** | `SMCClient` only permits writes to `Ftst`, `FS! `, `F[0-9]Md`, `F[0-9]md`, and `F[0-9]Tg`. |
| **Mutual XPC Pinning** | `CodeSigningPolicy` enforces Developer ID Team ID or strict 40-hex `cdhash` pinning (fail-closed). |
| **Heartbeat Watchdog** | The helper checks for a 15-second timeout every 5 seconds. Outside an active takeover or emergency override, it attempts to restore and verify macOS Auto on expiry. |
| **Root `ThermalFloor`** | While FanPulse controls the fans, the helper independently requests maximum RPM at 95 °C. This override clears below 90 °C. Three consecutive sensor failures trigger a return to automatic control. |
| **Sleep / Signals** | `WillSleep`, `SIGTERM`, and `SIGINT` abort active takeovers immediately and hand fans back to macOS. |

See [SECURITY.md](SECURITY.md) for full details and vulnerability reporting.

---

## Installation (Build from Source)

### Requirements
- macOS 15 (Sequoia) or newer (Apple Silicon & Intel)
- Xcode 16+ or Swift 6.0+ toolchain

### Build & Install

```bash
git clone https://github.com/slymanmrcan/fanpulse.git
cd fanpulse

# Run all unit tests (no root required)
make test

# Build, ad-hoc sign, and assemble dist/FanPulse.app
make app

# Or install directly into /Applications/FanPulse.app
make install
```

> **Optional Developer ID Signing**:
> ```bash
> FANPULSE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
> FANPULSE_TEAM_ID="TEAMID" \
> make app
> ```

### Read-Only CLI (`fanpulse-probe`)

```bash
# Human-readable report
make probe

# Machine-readable JSON (great for scripts & bug reports)
make probe-json
```

---

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Deep dive into the module boundaries, XPC protocol, and thermal control pipeline
- [DESIGN.md](DESIGN.md) — Visual design system and UI polish specification
- [SECURITY.md](SECURITY.md) — Security architecture and vulnerability reporting
- [CONTRIBUTING.md](CONTRIBUTING.md) — Development workflow and contribution guidelines
- [CHANGELOG.md](CHANGELOG.md) — Release history

---

## License

Released under the [MIT License](LICENSE).
