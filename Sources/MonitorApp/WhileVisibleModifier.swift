import AppKit
import MonitorAppCore
import SwiftUI

/// AppKit bridge observing `NSWindow.didChangeOcclusionStateNotification` and window attachment
/// so SwiftUI views receive exact visibility/occlusion transitions with zero polling.
private struct WindowOcclusionObserver: NSViewRepresentable {
    let isContainerOpen: Bool
    let onVisibilityChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isContainerOpen: isContainerOpen, onVisibilityChange: onVisibilityChange)
    }

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        context.coordinator.updateContainerOpen(isContainerOpen)
        context.coordinator.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: ObserverNSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        private var gate = VisibilityGate()
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private let onVisibilityChange: (Bool) -> Void

        init(isContainerOpen: Bool, onVisibilityChange: @escaping (Bool) -> Void) {
            self.onVisibilityChange = onVisibilityChange
            _ = gate.setContainerOpen(isContainerOpen)
        }

        func detach() {
            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
            observers.removeAll()
            observedWindow = nil
        }

        func updateContainerOpen(_ open: Bool) {
            if gate.setContainerOpen(open) {
                onVisibilityChange(gate.isEffectivelyVisible)
            }
        }

        func attach(to window: NSWindow?) {
            if observedWindow === window {
                evaluateWindow(window)
                return
            }

            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
            observers.removeAll()
            observedWindow = window

            guard let window else {
                if gate.updateWindowState(attached: false, visible: false, occluded: true) {
                    onVisibilityChange(gate.isEffectivelyVisible)
                }
                return
            }

            let occlusionToken = center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.evaluateWindow(self?.observedWindow)
                }
            }

            let closeToken = center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.gate.updateWindowState(attached: false, visible: false, occluded: true) {
                        self.onVisibilityChange(self.gate.isEffectivelyVisible)
                    }
                }
            }

            observers = [occlusionToken, closeToken]
            evaluateWindow(window)
        }

        private func evaluateWindow(_ window: NSWindow?) {
            guard let window else {
                if gate.updateWindowState(attached: false, visible: false, occluded: true) {
                    onVisibilityChange(gate.isEffectivelyVisible)
                }
                return
            }
            let isVisible = window.isVisible
            let isOccluded = !window.occlusionState.contains(.visible)
            if gate.updateWindowState(attached: true, visible: isVisible, occluded: isOccluded) {
                onVisibilityChange(gate.isEffectivelyVisible)
            }
        }
    }

    final class ObserverNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChange?(window)
        }
    }
}

/// ViewModifier that tracks `NSWindow.didChangeOcclusionStateNotification` and popover open state,
/// allowing SwiftUI state/chart updates to be completely silenced when the UI is hidden or occluded.
public struct WhileVisibleModifier: ViewModifier {
    let isContainerOpen: Bool
    let onVisibilityChange: (Bool) -> Void

    public init(isContainerOpen: Bool, onVisibilityChange: @escaping (Bool) -> Void) {
        self.isContainerOpen = isContainerOpen
        self.onVisibilityChange = onVisibilityChange
    }

    public func body(content: Content) -> some View {
        content.background(
            WindowOcclusionObserver(
                isContainerOpen: isContainerOpen,
                onVisibilityChange: onVisibilityChange
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
    }
}

extension View {
    public func whileVisible(
        isContainerOpen: Bool = true,
        onVisibilityChange: @escaping (Bool) -> Void
    ) -> some View {
        modifier(WhileVisibleModifier(isContainerOpen: isContainerOpen, onVisibilityChange: onVisibilityChange))
    }
}
