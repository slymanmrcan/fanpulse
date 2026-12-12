import AppKit
import Foundation
import MonitorAppCore

/// Immutable render input for the custom two-zone menu bar item.
/// Quantized values guarantee `Equatable` suppresses redraws whenever nothing visually changed.
public struct MenuBarRenderData: Sendable, Equatable {
    public let roundedCelsius: Int?
    public let roundedCPUPercent: Int?
    public let roundedGPUPercent: Int?
    public let roundedFanRPM: Int?
    /// Normalized fan speed ratio in `[0.0, 1.0]`, quantized to 5% steps for minimal redraws.
    public let fanFillRatioQuantized: Int?
    public let options: MenuBarDisplayOptions
    let hasFanFault: Bool

    public init(
        primaryCelsius: Double?,
        cpuLoadPercent: Double?,
        gpuLoadPercent: Double?,
        fanRPM: Double?,
        fanMinRPM: Double,
        fanMaxRPM: Double,
        options: MenuBarDisplayOptions,
        hasFanFault: Bool = false
    ) {
        self.roundedCelsius = primaryCelsius.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
        self.roundedCPUPercent = cpuLoadPercent.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
        self.roundedGPUPercent = gpuLoadPercent.flatMap { $0.isFinite ? Int($0.rounded()) : nil }
        if let rpm = fanRPM, rpm.isFinite {
            let clamped = max(0.0, rpm)
            self.roundedFanRPM = Int((clamped / 10.0).rounded() * 10.0)
            let span = max(100.0, fanMaxRPM - fanMinRPM)
            let rawFraction = min(1.0, max(0.0, (clamped - fanMinRPM) / span))
            self.fanFillRatioQuantized = Int((rawFraction * 20.0).rounded()) // 0...20 (5% steps)
        } else {
            self.roundedFanRPM = nil
            self.fanFillRatioQuantized = nil
        }
        self.options = options
        self.hasFanFault = hasFanFault
    }

    public var fanFillFraction: CGFloat {
        guard let q = fanFillRatioQuantized else { return 0.0 }
        return CGFloat(q) / 20.0
    }
}

/// Renders a crisp, template-compatible macOS menu bar `NSImage`:
/// - Left zone: fan glyph + larger single-line RPM + vertical mini RPM gauge bar.
/// - Right zone: compact 2-row thermal/load readout (e.g. `61°` over `C18% G6%`),
///   or a single centered line when only one non-fan metric is enabled.
@MainActor
public enum MenuBarStatusRenderer {
    private static let barHeight: CGFloat = 22.0

    public static func renderImage(for data: MenuBarRenderData) -> NSImage {
        let iconImage = NSImage(
            systemSymbolName: data.hasFanFault ? "exclamationmark.triangle.fill" : "fan.fill",
            accessibilityDescription: "FanPulse"
        )?.withSymbolConfiguration(.init(pointSize: 12.0, weight: .medium))

        let iconSize = iconImage?.size ?? NSSize(width: 14, height: 14)

        // Left zone: optional single-line larger fan RPM + mini vertical RPM bar
        let fanFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        let fanAttrs: [NSAttributedString.Key: Any] = [
            .font: fanFont,
            .foregroundColor: NSColor.black,
        ]
        let fanText: NSAttributedString? = data.options.showFanRPM ? {
            let text = data.roundedFanRPM.map { "\($0)" } ?? "--"
            return NSAttributedString(string: text, attributes: fanAttrs)
        }() : nil
        let fanTextSize = fanText?.size() ?? .zero

        let showGauge = data.options.showFanRPM
        let gaugeWidth: CGFloat = showGauge ? 3.5 : 0.0
        let gaugeHeight: CGFloat = 13.0

        // Right zone: Temperature, CPU%, GPU%
        let rightLines = makeRightZoneLines(for: data)
        let rightWidth: CGFloat = rightLines.map { $0.size().width }.max() ?? 0.0
        let hasRightZone = !rightLines.isEmpty

        // Horizontal layout calculation
        let leadingPad: CGFloat = 2.0
        let trailingPad: CGFloat = 2.0
        let iconToFanGap: CGFloat = fanText != nil ? 4.0 : 0.0
        let fanToGaugeGap: CGFloat = showGauge ? 3.5 : 0.0
        let dividerBlockWidth: CGFloat = (hasRightZone && fanText != nil) ? 9.0 : (hasRightZone ? 5.0 : 0.0)

        let totalWidth = ceil(
            leadingPad
            + iconSize.width
            + iconToFanGap
            + fanTextSize.width
            + fanToGaugeGap
            + gaugeWidth
            + dividerBlockWidth
            + rightWidth
            + trailingPad
        )

        let imageSize = NSSize(width: max(20.0, totalWidth), height: barHeight)
        let image = NSImage(size: imageSize, flipped: false) { rect in
            var x = leadingPad

            // 1. Fan icon
            if let icon = iconImage {
                let iconY = (rect.height - iconSize.height) / 2.0
                icon.draw(
                    in: NSRect(x: x, y: iconY, width: iconSize.width, height: iconSize.height),
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0
                )
            }
            x += iconSize.width

            // 2. Larger single-line fan RPM
            if let fanText {
                x += iconToFanGap
                let textY = (rect.height - fanTextSize.height) / 2.0
                fanText.draw(at: NSPoint(x: x, y: textY))
                x += fanTextSize.width
            }

            // 3. Mini vertical RPM gauge bar (capsule)
            if showGauge {
                x += fanToGaugeGap
                let gaugeY = (rect.height - gaugeHeight) / 2.0
                let trackRect = NSRect(x: x, y: gaugeY, width: gaugeWidth, height: gaugeHeight)
                let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: gaugeWidth / 2.0, yRadius: gaugeWidth / 2.0)
                NSColor.black.withAlphaComponent(0.24).setFill()
                trackPath.fill()

                // Minimum visible sliver (16%) when fan is spinning so gauge always reads as live
                let visualFill: CGFloat = (data.roundedFanRPM ?? 0) > 0
                    ? max(0.16, data.fanFillFraction)
                    : 0.0
                if visualFill > 0 {
                    let fillHeight = max(gaugeWidth, gaugeHeight * visualFill)
                    let fillRect = NSRect(x: x, y: gaugeY, width: gaugeWidth, height: fillHeight)
                    let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: gaugeWidth / 2.0, yRadius: gaugeWidth / 2.0)
                    NSColor.black.setFill()
                    fillPath.fill()
                }
                x += gaugeWidth
            }

            // 4. Subtle vertical divider between Fan zone and Right metrics zone
            if hasRightZone {
                if fanText != nil {
                    let divX = x + floor(dividerBlockWidth / 2.0)
                    let divRect = NSRect(x: divX, y: (rect.height - 12.0) / 2.0, width: 0.75, height: 12.0)
                    NSColor.black.withAlphaComponent(0.25).setFill()
                    NSBezierPath(rect: divRect).fill()
                }
                x += dividerBlockWidth

                // 5. Right zone: 1 centered line OR 2 stacked lines
                if rightLines.count == 1 {
                    let line = rightLines[0]
                    let size = line.size()
                    let y = (rect.height - size.height) / 2.0
                    line.draw(at: NSPoint(x: x, y: y))
                } else if rightLines.count >= 2 {
                    let top = rightLines[0]
                    let bottom = rightLines[1]
                    let topSize = top.size()
                    let bottomSize = bottom.size()
                    let lineGap: CGFloat = -1.5
                    let totalH = topSize.height + bottomSize.height + lineGap
                    let bottomY = (rect.height - totalH) / 2.0
                    let topY = bottomY + bottomSize.height + lineGap
                    top.draw(at: NSPoint(x: x, y: topY))
                    bottom.draw(at: NSPoint(x: x, y: bottomY))
                }
            }

            return true
        }

        image.isTemplate = true
        return image
    }

    private static func makeRightZoneLines(for data: MenuBarRenderData) -> [NSAttributedString] {
        let opts = data.options
        let tempStr: String? = opts.showTemperature ? {
            if let t = data.roundedCelsius { return "\(t)°" }
            return "--°"
        }() : nil
        let cpuStr: String? = opts.showCPULoad ? {
            if let c = data.roundedCPUPercent { return "C\(c)%" }
            return "C--%"
        }() : nil
        let gpuStr: String? = opts.showGPULoad ? {
            if let g = data.roundedGPUPercent { return "G\(g)%" }
            return "G--%"
        }() : nil

        let count = [tempStr, cpuStr, gpuStr].compactMap { $0 }.count
        guard count > 0 else { return [] }

        // Single metric on right side -> clean single centered line
        if count == 1 {
            let singleText: String
            if let t = tempStr {
                singleText = "\(t)C"
            } else if let c = cpuStr {
                singleText = c.replacingOccurrences(of: "C", with: "CPU ")
            } else if let g = gpuStr {
                singleText = g.replacingOccurrences(of: "G", with: "GPU ")
            } else {
                return []
            }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: NSColor.black,
            ]
            return [NSAttributedString(string: singleText, attributes: attrs)]
        }

        // 2 or 3 metrics -> crisp 2-row stacked block (top: primary temp or CPU, bottom: loads)
        let topAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        let bottomAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium),
            .foregroundColor: NSColor.black.withAlphaComponent(0.82),
        ]

        if let t = tempStr {
            let loadParts = [cpuStr, gpuStr].compactMap { $0 }.joined(separator: " ")
            return [
                NSAttributedString(string: "\(t)C", attributes: topAttrs),
                NSAttributedString(string: loadParts, attributes: bottomAttrs),
            ]
        } else {
            // Only CPU + GPU enabled
            return [
                NSAttributedString(string: cpuStr ?? "", attributes: topAttrs),
                NSAttributedString(string: gpuStr ?? "", attributes: bottomAttrs),
            ]
        }
    }
}
