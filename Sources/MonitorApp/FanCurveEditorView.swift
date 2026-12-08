import MonitorAppCore
import SwiftUI
import ThermalControlCore

/// Interactive draggable temperature-to-fan-speed curve editor + Load Feedforward sensitivity controls.
public struct FanCurveEditorView: View {
    @Binding public var settings: CustomCurveSettings
    public let currentTempCelsius: Double?
    public let strings: AppStrings
    public let onActivateCustom: () -> Void

    private let minCelsius: Double = 30.0
    private let maxCelsius: Double = 100.0

    public init(
        settings: Binding<CustomCurveSettings>,
        currentTempCelsius: Double?,
        strings: AppStrings = AppStrings(.system),
        onActivateCustom: @escaping () -> Void
    ) {
        self._settings = settings
        self.currentTempCelsius = currentTempCelsius
        self.strings = strings
        self.onActivateCustom = onActivateCustom
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(strings.temperatureCurveTitle, systemImage: "chart.xyaxis.line")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker(strings.interpolationLabel, selection: $settings.usePCHIP) {
                        Text("PCHIP").tag(true)
                        Text(strings.linearLabel).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 124)
                }

                GeometryReader { geo in
                    let size = geo.size
                    let curve = FanCurve(
                        points: settings.points.map { CurvePoint(celsius: $0.celsius, speedFraction: $0.speedFraction) },
                        interpolation: settings.usePCHIP ? .pchip : .linear
                    )

                    ZStack {
                        Canvas { context, canvasSize in
                            let rect = CGRect(origin: .zero, size: canvasSize)
                            context.fill(
                                Path(roundedRect: rect, cornerRadius: 8),
                                with: .color(.primary.opacity(0.035))
                            )

                            // Grid
                            for deg in stride(from: 40.0, through: 90.0, by: 10.0) {
                                let x = xPosition(celsius: deg, width: canvasSize.width)
                                var p = Path()
                                p.move(to: CGPoint(x: x, y: 0))
                                p.addLine(to: CGPoint(x: x, y: canvasSize.height))
                                context.stroke(p, with: .color(.primary.opacity(0.07)), lineWidth: 0.5)
                            }
                            for pct in [0.25, 0.5, 0.75] {
                                let y = yPosition(fraction: pct, height: canvasSize.height)
                                var p = Path()
                                p.move(to: CGPoint(x: 0, y: y))
                                p.addLine(to: CGPoint(x: canvasSize.width, y: y))
                                context.stroke(p, with: .color(.primary.opacity(0.07)), lineWidth: 0.5)
                            }

                            // 95°C emergency zone marker
                            let x95 = xPosition(celsius: 95.0, width: canvasSize.width)
                            var emergencyLine = Path()
                            emergencyLine.move(to: CGPoint(x: x95, y: 0))
                            emergencyLine.addLine(to: CGPoint(x: x95, y: canvasSize.height))
                            context.stroke(
                                emergencyLine,
                                with: .color(.red.opacity(0.5)),
                                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                            )

                            // Evaluated smooth curve + subtle area fill
                            var curvePath = Path()
                            let steps = 70
                            for i in 0...steps {
                                let c = minCelsius + (Double(i) / Double(steps)) * (maxCelsius - minCelsius)
                                let f = curve.evaluate(celsius: c)
                                let pt = CGPoint(
                                    x: xPosition(celsius: c, width: canvasSize.width),
                                    y: yPosition(fraction: f, height: canvasSize.height)
                                )
                                if i == 0 {
                                    curvePath.move(to: pt)
                                } else {
                                    curvePath.addLine(to: pt)
                                }
                            }

                            var areaPath = curvePath
                            areaPath.addLine(to: CGPoint(x: canvasSize.width, y: canvasSize.height))
                            areaPath.addLine(to: CGPoint(x: 0, y: canvasSize.height))
                            areaPath.closeSubpath()
                            context.fill(
                                areaPath,
                                with: .linearGradient(
                                    Gradient(colors: [
                                        Color.accentColor.opacity(0.22),
                                        Color.accentColor.opacity(0.01),
                                    ]),
                                    startPoint: CGPoint(x: 0, y: 0),
                                    endPoint: CGPoint(x: 0, y: canvasSize.height)
                                )
                            )

                            context.stroke(
                                curvePath,
                                with: .color(.accentColor),
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                            )

                            // Live temperature vertical crosshair
                            if let live = currentTempCelsius, live.isFinite {
                                let clamped = min(maxCelsius, max(minCelsius, live))
                                let x = xPosition(celsius: clamped, width: canvasSize.width)
                                let y = yPosition(fraction: curve.evaluate(celsius: clamped), height: canvasSize.height)
                                var liveLine = Path()
                                liveLine.move(to: CGPoint(x: x, y: 0))
                                liveLine.addLine(to: CGPoint(x: x, y: canvasSize.height))
                                context.stroke(liveLine, with: .color(.orange.opacity(0.65)), lineWidth: 1)

                                let glow = CGRect(x: x - 6, y: y - 6, width: 12, height: 12)
                                context.fill(Path(ellipseIn: glow), with: .color(.orange.opacity(0.25)))
                                let dot = CGRect(x: x - 3.5, y: y - 3.5, width: 7, height: 7)
                                context.fill(Path(ellipseIn: dot), with: .color(.orange))
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        // Draggable control point handles
                        ForEach(settings.points.indices, id: \.self) { index in
                            let pt = settings.points[index]
                            Circle()
                                .fill(Color.accentColor)
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                                .frame(width: 12, height: 12)
                                .position(
                                    x: xPosition(celsius: pt.celsius, width: size.width),
                                    y: yPosition(fraction: pt.speedFraction, height: size.height)
                                )
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            updatePoint(at: index, location: value.location, in: size)
                                            onActivateCustom()
                                        }
                                )
                                .help("\(Int(pt.celsius.rounded()))°C → \(Int((pt.speedFraction * 100).rounded()))%")
                        }
                    }
                }
                .frame(height: 142)

                HStack {
                    Text("30°C")
                    Spacer()
                    Text("65°C")
                    Spacer()
                    Text(strings.emergencyAxisLabel)
                        .foregroundStyle(.red.opacity(0.85))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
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

            // Load Feedforward & Cooldown card
            VStack(alignment: .leading, spacing: 7) {
                Toggle(strings.loadFeedforwardToggle, isOn: $settings.loadFeedforwardEnabled)
                    .font(.caption.weight(.medium))

                if settings.loadFeedforwardEnabled {
                    HStack {
                        Text(strings.cpuGpuThreshold)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.cpuLoadThresholdPercent, in: 30...90, step: 5) {
                            EmptyView()
                        }
                        .onChange(of: settings.cpuLoadThresholdPercent) { _, newValue in
                            settings.gpuLoadThresholdPercent = newValue
                            onActivateCustom()
                        }
                        Text("\(Int(settings.cpuLoadThresholdPercent))%")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }

                    HStack {
                        Text(strings.sustainDuration)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.loadSustainSeconds, in: 2...10, step: 1) {
                            EmptyView()
                        }
                        .onChange(of: settings.loadSustainSeconds) { _, _ in onActivateCustom() }
                        Text("\(Int(settings.loadSustainSeconds)) \(strings.secondsUnit)")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }

                    HStack {
                        Text(strings.preSpinFloor)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $settings.loadMinFloorFraction, in: 0.15...0.70, step: 0.05) {
                            EmptyView()
                        }
                        .onChange(of: settings.loadMinFloorFraction) { _, newVal in
                            settings.loadMaxFloorFraction = min(0.85, max(newVal + 0.15, settings.loadMaxFloorFraction))
                            onActivateCustom()
                        }
                        Text("\(Int((settings.loadMinFloorFraction * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }
                }

                Divider()

                Toggle(strings.rateBoostToggle, isOn: $settings.rateBoostEnabled)
                    .font(.caption.weight(.medium))
                    .onChange(of: settings.rateBoostEnabled) { _, _ in onActivateCustom() }

                HStack {
                    Text(strings.cooldownDelay)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Slider(value: $settings.cooldownSeconds, in: 0...30, step: 3) {
                        EmptyView()
                    }
                    .onChange(of: settings.cooldownSeconds) { _, _ in onActivateCustom() }
                    Text("\(Int(settings.cooldownSeconds)) \(strings.secondsUnit)")
                        .font(.caption2.monospacedDigit())
                        .frame(width: 34, alignment: .trailing)
                }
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

    private func xPosition(celsius: Double, width: CGFloat) -> CGFloat {
        let norm = (celsius - minCelsius) / (maxCelsius - minCelsius)
        return CGFloat(min(1.0, max(0.0, norm))) * width
    }

    private func yPosition(fraction: Double, height: CGFloat) -> CGFloat {
        let clamped = min(1.0, max(0.0, fraction))
        return CGFloat(1.0 - clamped) * height
    }

    private func updatePoint(at index: Int, location: CGPoint, in size: CGSize) {
        guard settings.points.indices.contains(index), size.width > 1, size.height > 1 else { return }
        let rawCelsius = minCelsius + Double(location.x / size.width) * (maxCelsius - minCelsius)
        let rawFraction = 1.0 - Double(location.y / size.height)

        let lowerBound = index > 0 ? settings.points[index - 1].celsius + 2.0 : minCelsius
        let upperBound = index < settings.points.count - 1 ? settings.points[index + 1].celsius - 2.0 : maxCelsius
        let clampedCelsius = min(upperBound, max(lowerBound, rawCelsius)).rounded()
        let clampedFraction = min(1.0, max(0.0, rawFraction))

        settings.points[index] = CustomCurveSettings.Point(
            celsius: clampedCelsius,
            speedFraction: clampedFraction
        )
    }
}
