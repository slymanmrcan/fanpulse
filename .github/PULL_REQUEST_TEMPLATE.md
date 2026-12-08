## Summary

<!-- Briefly describe what this PR changes and why. -->

## Type of Change

- [ ] Bug fix
- [ ] New feature
- [ ] Hardware / sensor catalog support
- [ ] Security / safety hardening
- [ ] Documentation / build / CI

## Testing & Verification

- [ ] `make test` passes locally with 0 warnings
- [ ] `make app` builds and passes `codesign --verify --deep --strict`
- [ ] Tested on real hardware (optional — specify Mac model & macOS version below)

**Hardware tested on (if applicable):**
- Model:
- macOS:

## Safety Checklist (for SMC / Helper / ThermalControlCore changes)

- [ ] Does not broaden `SMCClient.isAllowedWriteKey` beyond fan-control keys
- [ ] Preserves fail-closed `CodeSigningPolicy` pinning
- [ ] Preserves automatic fallback to macOS Auto on crash, sleep, or sensor fault
