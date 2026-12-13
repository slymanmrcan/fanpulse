import HardwareSensors
import MonitorAppCore
import SwiftUI
import ThermalControlCore

public struct PopoverRootView: View {
    @Bindable public var state: MonitorAppState
    public let onQuit: () -> Void

    private static let appVersion: String = {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.1.0"
    }()

    public init(state: MonitorAppState, onQuit: @escaping () -> Void) {
        self.state = state
        self.onQuit = onQuit
    }

    public var body: some View {
        let availableTabs: [MonitorTab] = state.hasHardwareFans
            ? MonitorTab.allCases
            : [.live, .processes, .settings]
        let effectiveTab: MonitorTab = (!state.hasHardwareFans && state.selectedTab == .curve)
            ? .live
            : state.selectedTab

        VStack(alignment: .leading, spacing: 11) {
            headerSection
            if let fault = state.speedFault {
                Label(state.strings.speedFault(fault), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.stoppedOnLock {
                Label(state.strings.lockedStop, systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !state.hasHardwareFans, state.snapshot?.silentHandoffWarning == true {
                Text(state.strings.helperReleasePending)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            }
            if state.hasHardwareFans {
                profileSelectorSection

                if state.preferences.profileMode == .manual {
                    manualFanControlSection
                }
            } else {
                fanlessMonitorNotice
            }

            Picker("Tab", selection: $state.selectedTab) {
                ForEach(availableTabs) { tab in
                    Text(state.strings.tabTitle(tab)).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ScrollView {
                switch effectiveTab {
                case .live:
                    liveTabContent
                case .curve:
                    FanCurveEditorView(
                        settings: $state.preferences.customCurve,
                        currentTempCelsius: state.snapshot?.primaryDieCelsius,
                        strings: state.strings,
                        onActivateCustom: {
                            if state.preferences.profileMode != .custom {
                                state.selectProfile(.custom)
                            }
                        }
                    )
                case .processes:
                    processTabContent
                case .settings:
                    settingsTabContent
                }
            }
            .scrollIndicators(.hidden)
            .frame(maxHeight: .infinity)

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("\(state.strings.offlineFooter) · v\(Self.appVersion)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onQuit()
                } label: {
                    Text(state.hasHardwareFans ? state.strings.quitReturnAuto : state.strings.quitSimple)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 404, height: 610)
        .whileVisible(isContainerOpen: state.isPopoverOpen) { visible in
            state.setUIVisible(visible)
        }
    }

    // MARK: - Header Card

    private var headerSection: some View {
        let snap = state.snapshot
        let temp = snap?.primaryDieCelsius
        let tempText = temp.map { String(format: "%.1f°C", $0) } ?? "--.-°C"
        let cpuText = snap?.load.cpuPercent.map { "\(Int($0.rounded()))%" } ?? "--%"
        let gpuText = snap?.load.gpuPercent.map { "\(Int($0.rounded()))%" } ?? "--%"
        let rpmText = snap?.primaryFanRPM.map { "\(Int($0.rounded()))" } ?? "--"
        let thermalDotColor: Color = {
            guard let temp else { return .secondary }
            if temp >= 85 { return .red }
            if temp >= 65 { return .orange }
            return .green
        }()

        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(thermalDotColor)
                        .frame(width: 8, height: 8)
                    Text(tempText)
                        .font(.system(size: 26, weight: .bold, design: .rounded).monospacedDigit())
                    if let snap, snap.thermalWarning {
                        Text(snap.appliedTargetsRPM.isEmpty ? state.strings.thermalWarningBadge : state.strings.emergencyMaxBadge)
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.red, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }

                HStack(spacing: 8) {
                    Label("CPU \(cpuText)", systemImage: "cpu")
                    Label("GPU \(gpuText)", systemImage: "square.grid.2x2")
                    if state.hasHardwareFans {
                        Label("\(rpmText) RPM", systemImage: "fan")
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 5) {
                let isBattery = snap?.powerSource == .battery
                let powerIcon = isBattery ? "battery.75percent" : "bolt.fill"
                let powerLabel = isBattery ? state.strings.powerBattery : state.strings.powerAC
                let intervalLabel = snap?.effectivePollIntervalSeconds.map {
                    String(format: "%.0f%@", $0, state.strings.secondsUnit)
                } ?? state.strings.pollingPaused

                HStack(spacing: 4) {
                    Image(systemName: powerIcon)
                        .font(.system(size: 9))
                    Text("\(powerLabel) · \(intervalLabel)")
                        .font(.caption2.monospacedDigit())
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.primary.opacity(0.06), in: Capsule())

                Text(state.hasHardwareFans ? state.preferences.profileMode.displayName : state.strings.monitorOnlyBadge)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(state.hasHardwareFans ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (state.hasHardwareFans ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)),
                        in: Capsule()
                    )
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

    // MARK: - Fanless Mac Notice

    private var fanlessMonitorNotice: some View {
        HStack(spacing: 7) {
            Image(systemName: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(state.strings.fanlessMacNotice)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - One-Click Profile Selector

    private var profileSelectorSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                ForEach(ProfileMode.allCases) { mode in
                    ProfileModeButton(
                        title: shortTitle(for: mode),
                        iconName: iconName(for: mode),
                        isSelected: state.preferences.profileMode == mode
                    ) {
                        state.selectProfile(mode)
                    }
                }
            }
            Group {
                if state.preferences.profileMode == .silent, let snap = state.snapshot, snap.profileMode == .silent {
                    if state.preferences.automaticOnly {
                        Text(state.strings.fanControlStopped).foregroundStyle(.orange)
                    } else if snap.silentCoolingRequested {
                        if snap.appliedTargetsRPM.isEmpty {
                            Text(state.strings.silentCoolingUnavailable).foregroundStyle(.orange)
                        } else {
                            Text(state.strings.profileDescription(.silent))
                        }
                    } else if snap.automaticControlConfirmed {
                        Text(state.strings.automaticConfirmed)
                    } else if snap.helperState?.thermalFloorActive == true && snap.helperError == nil {
                        Text(state.strings.coolingBeforeRelease).foregroundStyle(.orange)
                    } else {
                        Text(state.strings.retryAutomatic).foregroundStyle(.orange)
                    }
                } else {
                    Text(state.strings.profileDescription(state.preferences.profileMode))
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func shortTitle(for mode: ProfileMode) -> String {
        switch mode {
        case .silent: return "Silent"
        case .balanced: return "Balanced"
        case .aggressiveBuild: return "Build"
        case .custom: return "Custom"
        case .manual: return "Manual"
        }
    }

    private func iconName(for mode: ProfileMode) -> String {
        switch mode {
        case .silent: return "leaf"
        case .balanced: return "gauge.medium"
        case .aggressiveBuild: return "flame"
        case .custom: return "slider.horizontal.3"
        case .manual: return "dial.medium"
        }
    }

    // MARK: - Manual RPM Sliders

    private var manualFanControlSection: some View {
        let fans = state.snapshot?.fanSystem.fans ?? []
        return VStack(alignment: .leading, spacing: 6) {
            if fans.isEmpty {
                Text(state.strings.noHardwareFan)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(fans, id: \.index) { fan in
                    let minRPM = max(0.0, fan.minRPM)
                    let maxRPM = max(minRPM + 100.0, fan.maxRPM)
                    let currentTarget = state.preferences.manualTargetsRPM[fan.index] ?? fan.actualRPM
                    let binding = Binding<Double>(
                        get: { min(maxRPM, max(minRPM, currentTarget)) },
                        set: { state.setManualTarget(fanIndex: fan.index, rpm: $0) }
                    )
                    HStack(spacing: 8) {
                        Text(fan.label)
                            .font(.caption2.weight(.medium))
                            .frame(width: 56, alignment: .leading)
                        Slider(value: binding, in: minRPM...maxRPM, step: 50)
                        Text("\(Int(binding.wrappedValue.rounded())) RPM")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 64, alignment: .trailing)
                    }
                }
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

    // MARK: - Live Tab

    private var liveTabContent: some View {
        let history = state.chartHistory
        let maxFanRPM = max(2500.0, (state.snapshot?.fanSystem.fans.map(\.maxRPM).max() ?? 4900.0))

        return VStack(alignment: .leading, spacing: 9) {
            LiveSparklineChartView(
                title: state.strings.chartTemperature,
                systemImage: "thermometer.medium",
                unit: "°C",
                yMin: 25,
                yMax: 105,
                guideLineValue: 95,
                guideLineColor: .red.opacity(0.55),
                series: [
                    ChartSeriesStyle(label: "CPU", points: history.cpuTemp, color: .orange),
                    ChartSeriesStyle(label: "GPU", points: history.gpuTemp, color: .purple),
                ]
            )

            LiveSparklineChartView(
                title: state.strings.chartSystemLoad,
                systemImage: "cpu",
                unit: "%",
                yMin: 0,
                yMax: 100,
                guideLineValue: state.preferences.customCurve.cpuLoadThresholdPercent,
                guideLineColor: .blue.opacity(0.4),
                series: [
                    ChartSeriesStyle(label: "CPU", points: history.cpuLoad, color: .blue),
                    ChartSeriesStyle(label: "GPU", points: history.gpuLoad, color: .teal),
                ]
            )

            if state.hasHardwareFans {
                LiveSparklineChartView(
                    title: state.strings.chartFanSpeed,
                    systemImage: "fan",
                    unit: " RPM",
                    yMin: 0,
                    yMax: maxFanRPM,
                    series: [
                        ChartSeriesStyle(label: state.strings.fanActualLabel, points: history.fanActualRPM, color: .green),
                        ChartSeriesStyle(label: state.strings.fanTargetLabel, points: history.fanTargetRPM, color: .mint, dashed: true),
                    ]
                )
                if let snapshot = state.snapshot {
                    ForEach(snapshot.fanSystem.fans, id: \.index) { fan in
                        let target = snapshot.appliedTargetsRPM[fan.index] ?? fan.targetRPM
                        HStack {
                            Label("Fan \(fan.index + 1)", systemImage: "fan")
                            Spacer()
                            Text("\(state.strings.fanActualLabel) \(String(format: "%.0f", fan.actualRPM))")
                            Text("\(state.strings.fanTargetLabel) \(target.map { String(format: "%.0f", $0) } ?? "—") RPM")
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                    }
                }
            }

            if let snap = state.snapshot, !snap.temperatures.isEmpty {
                sensorSummaryGrid(snap.temperatures)
            }
        }
    }

    private func sensorSummaryGrid(_ readings: [TemperatureReading]) -> some View {
        let agg = SensorAggregator.aggregate(readings)
        let rows: [(String, Double)] = [
            ("CPU P-Core", agg.cpuP),
            ("CPU E-Core", agg.cpuE),
            ("GPU", agg.gpu),
            ("SSD / NAND", agg.storage),
            (state.strings.batterySensorLabel, agg.battery),
        ].compactMap { label, value in
            value.map { (label, $0) }
        }

        let columns = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
        ]

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "sensor.tag.radiowaves.forward")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(state.strings.sensorSummaryTitle(count: readings.count))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(rows, id: \.0) { label, value in
                    HStack {
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%.1f°C", value))
                            .font(.caption2.weight(.medium).monospacedDigit())
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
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

    // MARK: - Settings & Helper Tab

    private var settingsTabContent: some View {
        let s = state.strings
        return VStack(alignment: .leading, spacing: 10) {
            settingsCard {
                VStack(alignment: .leading, spacing: 7) {
                    Label(s.languageSectionTitle, systemImage: "globe")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Picker(s.languageSectionTitle, selection: $state.language) {
                        ForEach(AppLanguage.allCases) { option in
                            Text(s.languageOptionTitle(option)).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    Label(s.startupShortcutsSectionTitle, systemImage: "command")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    let loginBinding = Binding<Bool>(
                        get: { state.launchAtLoginStatus.isEnabled },
                        set: { state.setLaunchAtLogin($0) }
                    )
                    Toggle(s.launchAtLoginToggle, isOn: loginBinding)
                        .disabled(state.launchAtLoginStatus == .outsideAppBundle)

                    if state.launchAtLoginStatus == .outsideAppBundle {
                        Text(s.launchAtLoginOutsideBundle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else if let msg = state.launchAtLoginMessage {
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    if state.hasHardwareFans {
                        Label(s.lockProtection, systemImage: "lock.shield")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Toggle(s.globalHotkeyToggle, isOn: $state.preferences.globalHotkeyEnabled)
                        Text(s.globalHotkeyFootnote)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    Label(s.menuBarSectionTitle, systemImage: "menubar.rectangle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Toggle(s.toggleTemperature, isOn: $state.preferences.menuBarDisplay.showTemperature)
                    Toggle(s.toggleCPULoad, isOn: $state.preferences.menuBarDisplay.showCPULoad)
                    Toggle(s.toggleGPULoad, isOn: $state.preferences.menuBarDisplay.showGPULoad)
                    if state.hasHardwareFans {
                        Toggle(s.toggleFanRPM, isOn: $state.preferences.menuBarDisplay.showFanRPM)
                    }
                }
                .font(.caption)
            }

            settingsCard {
                VStack(alignment: .leading, spacing: 6) {
                    Label(s.pollingSectionTitle, systemImage: "bolt.badge.clock")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(s.acPollingInterval)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(value: $state.preferences.pollingPolicy.acIntervalSeconds, in: 1...10, step: 1)
                        Text("\(Int(state.preferences.pollingPolicy.acIntervalSeconds)) \(s.secondsUnit)")
                            .font(.caption2.monospacedDigit())
                            .frame(width: 34, alignment: .trailing)
                    }
                    Text(s.pollingFootnote)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if state.hasHardwareFans {
                HelperStatusView(
                    daemonStatus: state.daemonStatus,
                    daemonMessage: state.daemonMessage,
                    helperState: state.snapshot?.helperState,
                    helperError: state.snapshot?.helperError,
                    historyMemoryBytes: state.chartHistory.estimatedMemoryBytes,
                    strings: s,
                    onRegister: { state.registerHelper() },
                    onUnregister: { state.unregisterHelper() },
                    onRefresh: { state.refreshHelperStatus() }
                )
            }
        }
    }

    private var processTabContent: some View {
        let s = state.strings
        return VStack(alignment: .leading, spacing: 10) {
            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(s.cpuLeaders, systemImage: "cpu")
                        Spacer()
                        Label("5 \(s.secondsUnit)", systemImage: "arrow.clockwise")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.semibold))
                    if state.processLoads.isEmpty {
                        Text(state.processSampleReady ? s.noProcesses : s.samplingProcesses)
                            .foregroundStyle(.secondary)
                    } else {
                        Grid(alignment: .trailing, horizontalSpacing: 10, verticalSpacing: 7) {
                            GridRow {
                                Text(s.appColumn).frame(maxWidth: .infinity, alignment: .leading)
                                Text("PID")
                                Text("CPU")
                                Text("RAM")
                            }
                            .foregroundStyle(.secondary)
                            .font(.caption2.weight(.medium))
                            ForEach(state.processLoads, id: \.name) { row in
                                GridRow {
                                    Text(row.name)
                                        .lineLimit(1).truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .help(row.name)
                                    Text(String(row.pid)).foregroundStyle(.secondary)
                                    Text(String(format: "%.1f%%", row.cpu))
                                        .foregroundStyle(Color.accentColor).bold()
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: row.bytes),
                                                                  countStyle: .memory))
                                }
                            }
                        }
                        .monospacedDigit()
                    }
                    Text(s.processNote).font(.caption2).foregroundStyle(.secondary)
                }
            }
            settingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(s.heatEvents, systemImage: "thermometer.high")
                        Spacer()
                        Text("≥ 80 °C").foregroundStyle(.orange)
                    }
                    .font(.caption.weight(.semibold))
                    if state.temperatureEvents.isEmpty {
                        Text(s.noHeatEvents).foregroundStyle(.secondary)
                    }
                    ForEach(state.temperatureEvents, id: \.date) { event in
                        Divider()
                        DisclosureGroup {
                            if event.apps.isEmpty { Text(s.noProcesses) }
                            ForEach(event.apps, id: \.name) { app in
                                HStack {
                                    Text(app.name).lineLimit(1)
                                    Spacer()
                                    Text(String(format: "%.1f%%", app.cpu)).monospacedDigit()
                                }
                                .foregroundStyle(.secondary).padding(.vertical, 2)
                            }
                        } label: {
                            HStack {
                                Text(event.date, format: .dateTime.day().month().hour().minute().second())
                                Text(String(format: "%.1f °C", event.celsius)).foregroundStyle(.orange)
                                Spacer()
                                Text(event.apps.first?.name ?? "—").lineLimit(1)
                            }
                            .monospacedDigit()
                        }
                    }
                    Text(s.localHeatEvents).font(.caption2).foregroundStyle(.secondary)
                    if state.processSaveFailed { Text(s.saveEventsFailed).foregroundStyle(.orange) }
                }
            }
        }
        .font(.caption)
    }

    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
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

private struct ProfileModeButton: View {
    let title: String
    let iconName: String
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: iconName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .regular))
            }
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary.opacity(isHovered ? 0.96 : 0.82))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                isSelected
                    ? Color.accentColor.opacity(0.20)
                    : Color.primary.opacity(isHovered ? 0.10 : 0.045),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        isSelected
                            ? Color.accentColor.opacity(0.85)
                            : Color.primary.opacity(isHovered ? 0.18 : 0.07),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
