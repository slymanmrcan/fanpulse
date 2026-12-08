# FanPulse — UI & Visual Design Spec (`DESIGN.md`)

> Purpose: Establish a cohesive, native macOS design language for **FanPulse** before polishing the popover UI and capturing official README screenshots.

---

## 1. Design Philosophy

FanPulse is a **precision hardware instrument**, not a flashy gaming dashboard. It should feel like an Apple-built utility (akin to Activity Monitor, Control Center, and macOS Sequoia's native menu bar popovers):

- **Calm at rest, unmistakable under load**: Quiet neutral surfaces when cool; crisp semantic color accents only when temperatures climb or fan override activates.
- **Zero visual jitter**: Every live numeric metric uses `.monospacedDigit()` and fixed widths so numbers never cause horizontal layout shifts.
- **Information density with breathing room**: Clear visual hierarchy (Primary KPI → Mode Selector → Live Charts → Secondary Details) inside a compact `384 × 540 pt` popover.
- **Zero wasted frames**: No continuous SwiftUI animations while the popover is hidden (`WhileVisibleModifier` occlusion gate).

---

## 2. Color System (Light & Dark Mode Native)

Avoid hardcoded hex backgrounds; rely on macOS semantic materials (`.ultraThinMaterial`, `.primary.opacity(...)`, `.secondary`) paired with consistent thermal semantics:

| Role | Token / Color | Usage |
| :--- | :--- | :--- |
| **Cool / Nominal** | `.green` / `.mint` | Fan actual RPM, healthy helper status, armed `ThermalFloor` |
| **Warm / Active Load** | `.orange` | CPU die temperature curve, active thermal crosshair |
| **Critical / Emergency** | `.red` | `≥ 95 °C` emergency guide line, `EMERGENCY MAX` pill, destructive quit action |
| **Compute Load** | `.blue` / `.teal` | CPU load (`.blue`), GPU load (`.teal`), load threshold guide line |
| **GPU Thermal** | `.purple` | GPU die temperature series |
| **Card Surface** | `.primary.opacity(0.045)` + `1pt` subtle stroke `.primary.opacity(0.08)` | Grouped telemetry cards, sensor summary grid, helper status card |

---

## 3. Typography & Layout Rhythm

- **Primary Temperature Readout**: `26 pt`, `.bold`, `.rounded`, `.monospacedDigit()`
- **Secondary KPI Strip** (`CPU · GPU · RPM`): `11 pt` (`.caption`), `.monospacedDigit()`, `.secondary`
- **Section Headers**: `11 pt` (`.caption`), `.semibold`, `.secondary`, uppercase tracking optional
- **Card Padding**: `10 pt` internal padding, `10 pt` corner radius (`RoundedRectangle(cornerRadius: 10, style: .continuous)`)
- **Section Spacing**: `12 pt` vertical stack spacing; `14 pt` outer popover padding

---

## 4. Popover Information Architecture (Polish Roadmap)

### A. Header Card (Hero Telemetry)
- Left: Large live primary die temperature (`48.2°C`) + thermal state dot (green `< 65°C`, orange `65–85°C`, red `≥ 85°C`) + inline `EMERGENCY MAX` badge when triggered.
- Below left: Compact pill row for `CPU %`, `GPU %`, and `Fan RPM` with SF Symbols (`cpu`, `gpu`, `fan`).
- Right: Power source & polling badge (`AC · 2s` / `Battery · 10s` / `Paused`) + active profile accent pill.

### B. One-Click Profile Strip
- 5 equal-width segmented pills (`Silent`, `Balanced`, `Build`, `Custom`, `Manual`) with subtle SF Symbols (`leaf`, `gauge.medium`, `flame`, `slider.horizontal.3`, `dial.medium`).
- Smooth selection highlight with `Color.accentColor.opacity(0.18)` fill and `1 pt` border.
- Concise 1-line description below explaining exact behavior in the active language (EN/TR).

### C. Tabbed Body (`Live` · `Curve` · `Settings`)
1. **Live Tab**:
   - 3 clean `LiveSparklineChartView` cards (Temperature, System Load, Fan Speed) with subtle gradient area fill under primary lines, crisp dashed target/threshold lines, and right-aligned current value badges.
   - **Sensor Summary Card**: 2-column compact grid (CPU P-Core, CPU E-Core, GPU, SSD/NAND, Battery) instead of a tall single list, keeping the popover scannable without scrolling.
2. **Curve Tab**:
   - Interactive PCHIP/Linear canvas with clearer axis labels (`30°C`–`100°C`, `0%`–`100%`), subtle filled area under the curve, live temperature crosshair with tooltip pill, and draggable control handles with hover/active ring.
   - Grouped "Proactive Controls" card for Load Feedforward, `dT/dt` Rapid-Rise Boost, and Cooldown Hold.
3. **Settings Tab**:
   - Grouped cards: **Language** (`System / English / Türkçe`), **Menu Bar Indicators**, **Power-Efficient Polling**, and **Privileged Helper (`SMAppService`)** with clear status pill, PID/ThermalFloor readout, and RingBuffer footprint.

### D. Footer Bar
- Left: Shield icon + `Offline · Zero Telemetry` + app version (`v0.1.0`).
- Right: Clean `Quit (Restore Auto)` button.

---

## 5. App Icon & Screenshot Guidelines

- **App Icon**: `assets/FanPulse.icns` (source `assets/AppIcon-1024.png`) — dark anodized graphite squircle with precision radial turbine blades and cyan-to-amber thermal pulse accent ring.
- **Screenshots for `README.md`** (to be captured after UI polish):
  - `docs/screenshots/live-dark.png` — Live tab in Dark Mode (active workload showing sparklines & fan ramp)
  - `docs/screenshots/curve-dark.png` — Curve editor tab showing draggable PCHIP curve & feedforward controls
  - `docs/screenshots/settings-dark.png` — Settings tab showing EN/TR switcher & Helper status
  - Capture at 2× Retina (`@2x`), clean desktop backdrop, both Dark Mode (primary) and optional Light Mode.
