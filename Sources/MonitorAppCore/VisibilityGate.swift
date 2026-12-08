import Foundation

/// Pure visibility/occlusion gate used by `WhileVisibleModifier` to guarantee
/// zero SwiftUI chart/panel state updates while a popover or window is hidden or occluded.
public struct VisibilityGate: Sendable, Equatable {
    public private(set) var isAttachedToWindow: Bool = false
    public private(set) var isWindowVisible: Bool = false
    public private(set) var isOccluded: Bool = true
    public private(set) var isContainerOpen: Bool = false

    public init() {}

    /// `true` iff the view is attached to a non-occluded visible window inside an open container.
    public var isEffectivelyVisible: Bool {
        isContainerOpen && isAttachedToWindow && isWindowVisible && !isOccluded
    }

    @discardableResult
    public mutating func setContainerOpen(_ open: Bool) -> Bool {
        let before = isEffectivelyVisible
        isContainerOpen = open
        if !open {
            isOccluded = true
        }
        return before != isEffectivelyVisible
    }

    @discardableResult
    public mutating func updateWindowState(attached: Bool, visible: Bool, occluded: Bool) -> Bool {
        let before = isEffectivelyVisible
        isAttachedToWindow = attached
        isWindowVisible = visible
        isOccluded = occluded
        return before != isEffectivelyVisible
    }
}
