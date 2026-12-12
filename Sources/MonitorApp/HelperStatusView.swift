import HelperXPC
import MonitorAppCore
import ServiceManagement
import SwiftUI

/// Privileged helper (`SMAppService.daemon`) registration & live safety status panel.
public struct HelperStatusView: View {
    public let daemonStatus: HelperDaemonStatus
    public let daemonMessage: String?
    public let helperState: HelperStateSnapshot?
    public let helperError: String?
    public let historyMemoryBytes: Int
    public let strings: AppStrings
    public let onRegister: () -> Void
    public let onUnregister: () -> Void
    public let onRefresh: () -> Void

    public init(
        daemonStatus: HelperDaemonStatus,
        daemonMessage: String?,
        helperState: HelperStateSnapshot?,
        helperError: String?,
        historyMemoryBytes: Int,
        strings: AppStrings = AppStrings(.system),
        onRegister: @escaping () -> Void,
        onUnregister: @escaping () -> Void,
        onRefresh: @escaping () -> Void
    ) {
        self.daemonStatus = daemonStatus
        self.daemonMessage = daemonMessage
        self.helperState = helperState
        self.helperError = helperError
        self.historyMemoryBytes = historyMemoryBytes
        self.strings = strings
        self.onRegister = onRegister
        self.onUnregister = onUnregister
        self.onRefresh = onRefresh
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(strings.helperTitle, systemImage: "shield.lefthalf.filled")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                statusBadge
            }

            HStack(spacing: 6) {
                Button(strings.helperInstallButton) {
                    onRegister()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(daemonStatus == .enabled)

                Button(strings.helperRemoveButton) {
                    onUnregister()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(daemonStatus == .notRegistered || daemonStatus == .notFound)

                Button(strings.helperLoginItemsButton) {
                    SMAppService.openSystemSettingsLoginItems()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button {
                    onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 24, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(strings.helperRefreshHelp)
            }

            if let msg = daemonMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let state = helperState {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Helper PID: \(state.helperPID)")
                        Spacer()
                        if state.releasePending {
                            Text(strings.helperReleasePending).foregroundStyle(.orange)
                        } else if state.hasActiveHold {
                            Text(strings.helperActiveHold(ownerPID: state.ownerPID))
                        } else if !state.thermalFloorActive {
                            Text(strings.helperAutoNoHold)
                        }
                    }
                    HStack {
                        Text("Root ThermalFloor:")
                        Spacer()
                        if state.thermalFloorActive {
                            Text(strings.helperThermalFloorEmergency).foregroundStyle(.red)
                        } else if state.releasePending || state.lastError != nil || helperError != nil {
                            Text(strings.helperCheckRequired).foregroundStyle(.orange)
                        } else {
                            Text(strings.helperThermalFloorReady).foregroundStyle(.green)
                        }
                    }
                }
                .font(.caption2.monospacedDigit())
                .padding(7)
                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            if let err = helperError ?? helperState?.lastError {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text(strings.ringBufferMemoryLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                let kb = Double(historyMemoryBytes) / 1024.0
                Text(String(format: "%.1f KB / 512 KB", kb))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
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

    private var effectiveStatus: HelperDaemonStatus {
        helperState != nil ? .enabled : daemonStatus
    }

    private var statusBadge: some View {
        let status = effectiveStatus
        let color: Color = {
            switch status {
            case .enabled: return .green
            case .requiresApproval: return .orange
            case .notRegistered, .notFound, .unknown: return .secondary
            }
        }()
        return Text(strings.helperStatusBadge(status))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}
