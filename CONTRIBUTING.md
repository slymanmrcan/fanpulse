# Contributing to FanPulse

Thank you for your interest in contributing to **FanPulse**!

## Development Requirements

- macOS 15 (Sequoia) or newer
- Xcode 16+ / Swift 6.0+ toolchain
- Zero external SwiftPM dependencies (we intentionally keep `Package.swift` dependency-free)

## Quick Start

```bash
# Run all unit tests (runs cleanly without root privileges using InMemorySMCTransport)
make test

# Build debug binaries
make build

# Run the read-only hardware probe CLI
make probe

# Build and ad-hoc sign dist/FanPulse.app
make app
```

## Project Structure

- `Sources/CHardwarePrivate` — Minimal C bridge (`SMCParamStruct` with `_Static_assert`, `dlopen` IOHID wrapper)
- `Sources/HardwareSMC` — Thread-safe `Mutex`-protected SMC client, key inventory, codec, and write allowlist
- `Sources/HardwareSensors` — Dynamic `#KEY` discovery, M1–M6 & Intel sensor catalog, outlier filtering
- `Sources/LoadSampler` — Low-overhead CPU (`host_statistics`) and GPU (`IOAccelerator`) load sampling
- `Sources/ThermalControlCore` — Hybrid thermal pipeline (EMA smoother, PCHIP/linear curve, load feedforward, `dT/dt`, safety policy, stabilizer, fan handoff)
- `Sources/HelperXPC` — Plain-plist XPC protocol and fail-closed `CodeSigningPolicy`
- `Sources/FanControlHelperCore` / `Sources/FanControlHelper` — Privileged `SMAppService.daemon` helper
- `Sources/MonitorAppCore` / `Sources/MonitorApp` — Menu bar UI, polling policy, bounded `RingBuffer`, EN/TR localization
- `Sources/HardwareProbe` — Read-only `fanpulse-probe` diagnostic CLI

## Coding & Review Guidelines

1. **Swift 6 strict concurrency**: All new code must build cleanly with zero warnings under Swift 6.
2. **Zero external dependencies**: Avoid adding third-party packages unless strictly justified.
3. **Hardware safety first**: Any change touching `SMCClient`, `FanHandoff`, `SafetyPolicy`, or `FanControlHelperCore` must include deterministic unit tests using `InMemorySMCTransport`.
4. **Hardware reports**: If you're adding sensor support for a new Mac model, please attach `fanpulse-probe --json` output to your PR or issue.

## Submitting a Pull Request

1. Fork the repository and create a topic branch (`git checkout -b feat/your-feature`).
2. Run `make test` and ensure all tests pass with 0 warnings.
3. Open a PR using the repository's pull request template.
