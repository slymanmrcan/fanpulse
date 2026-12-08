import MonitorAppCore
import SwiftUI

public struct ChartSeriesStyle {
    public let label: String
    public let points: [ThermalHistoryPoint]
    public let color: Color
    public let dashed: Bool

    public init(label: String, points: [ThermalHistoryPoint], color: Color, dashed: Bool = false) {
        self.label = label
        self.points = points
        self.color = color
        self.dashed = dashed
    }
}

/// Ultra-lightweight native SwiftUI `Canvas` sparkline/multi-series chart.
/// Zero third-party frameworks; only redrawn when `WhileVisibleModifier` allows state updates.
public struct LiveSparklineChartView: View {
    public let title: String
    public let systemImage: String?
    public let unit: String
    public let yMin: Double
    public let yMax: Double
    public let guideLineValue: Double?
    public let guideLineColor: Color
    public let series: [ChartSeriesStyle]

    public init(
        title: String,
        systemImage: String? = nil,
        unit: String,
        yMin: Double,
        yMax: Double,
        guideLineValue: Double? = nil,
        guideLineColor: Color = .red.opacity(0.45),
        series: [ChartSeriesStyle]
    ) {
        self.title = title
        self.systemImage = systemImage
        self.unit = unit
        self.yMin = yMin
        self.yMax = max(yMin + 1.0, yMax)
        self.guideLineValue = guideLineValue
        self.guideLineColor = guideLineColor
        self.series = series
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 8) {
                    ForEach(Array(series.enumerated()), id: \.offset) { _, item in
                        HStack(spacing: 4) {
                            Circle()
                                .fill(item.color)
                                .frame(width: 6, height: 6)
                            if let latest = item.points.last {
                                Text("\(item.label) \(String(format: "%.0f", latest.value))\(unit)")
                                    .font(.caption2.weight(.medium).monospacedDigit())
                                    .foregroundStyle(.primary)
                            } else {
                                Text("\(item.label) --")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Canvas { context, size in
                let rect = CGRect(origin: .zero, size: size)
                let bgPath = Path(roundedRect: rect, cornerRadius: 7)
                context.fill(bgPath, with: .color(.primary.opacity(0.035)))

                // Horizontal grid lines (25%, 50%, 75%)
                for fraction in [0.25, 0.5, 0.75] {
                    let y = size.height * (1.0 - fraction)
                    var grid = Path()
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(grid, with: .color(.primary.opacity(0.07)), lineWidth: 0.5)
                }

                // Optional safety / threshold guide line
                if let guide = guideLineValue, guide >= yMin, guide <= yMax {
                    let norm = (guide - yMin) / (yMax - yMin)
                    let y = size.height * (1.0 - norm)
                    var guidePath = Path()
                    guidePath.move(to: CGPoint(x: 0, y: y))
                    guidePath.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(
                        guidePath,
                        with: .color(guideLineColor),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
                }

                // Plot each series (primary non-dashed series gets a subtle area gradient)
                let spanY = yMax - yMin
                let padY: Double = 3.0
                let usableH = max(1.0, size.height - padY * 2.0)

                for (seriesIdx, item) in series.enumerated() where item.points.count >= 2 {
                    let pts = item.points
                    let n = pts.count
                    var linePath = Path()
                    var lastPoint = CGPoint.zero

                    for (idx, pt) in pts.enumerated() {
                        let x = size.width * (Double(idx) / Double(max(1, n - 1)))
                        let normY = min(1.0, max(0.0, (pt.value - yMin) / spanY))
                        let y = padY + usableH * (1.0 - normY)
                        let cgPt = CGPoint(x: x, y: y)
                        if idx == 0 {
                            linePath.move(to: cgPt)
                        } else {
                            linePath.addLine(to: cgPt)
                        }
                        lastPoint = cgPt
                    }

                    if seriesIdx == 0 && !item.dashed {
                        var fillPath = linePath
                        fillPath.addLine(to: CGPoint(x: size.width, y: size.height))
                        fillPath.addLine(to: CGPoint(x: 0, y: size.height))
                        fillPath.closeSubpath()
                        let gradient = Gradient(colors: [
                            item.color.opacity(0.20),
                            item.color.opacity(0.01),
                        ])
                        context.fill(
                            fillPath,
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: 0, y: 0),
                                endPoint: CGPoint(x: 0, y: size.height)
                            )
                        )
                    }

                    let style = item.dashed
                        ? StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [4, 3])
                        : StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round)
                    context.stroke(linePath, with: .color(item.color), style: style)

                    if !item.dashed {
                        let dotRect = CGRect(x: lastPoint.x - 2.5, y: lastPoint.y - 2.5, width: 5, height: 5)
                        context.fill(Path(ellipseIn: dotRect), with: .color(item.color))
                    }
                }
            }
            .frame(height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
