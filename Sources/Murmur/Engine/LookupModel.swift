import AppKit
import Foundation
import Observation
import MurmurCore

/// Single-source-of-truth hover tracker for `LookupPanel`.
/// Because `LookupPanel` is a non-activating panel over background apps, per-view
/// `NSTrackingArea`s can lose `mouseExited` during SwiftUI relayouts and leave
/// multiple rows stuck highlighted. Instead, `LookupController` feeds the exact
/// card-local pointer coordinate here and at most ONE target `id` is ever hovered.
@MainActor @Observable
final class LookupHoverTracker {
    private struct Target {
        var rect: CGRect
        var clippedToScroll: Bool
        var zOrder: Int
        var enabled: Bool
        var pointingCursor: Bool
    }

    /// The single currently hovered control identifier, or nil when hovering nothing.
    private(set) var hoveredID: String?

    @ObservationIgnored private var targets: [String: Target] = [:]
    @ObservationIgnored private var scrollViewport: CGRect?
    @ObservationIgnored private var lastPointer: CGPoint?
    @ObservationIgnored private var holdingPointingCursor = false

    func isHovered(_ id: String) -> Bool {
        hoveredID == id
    }

    func register(
        id: String,
        rect: CGRect,
        clippedToScroll: Bool = false,
        zOrder: Int = 1,
        enabled: Bool = true,
        pointingCursor: Bool = true
    ) {
        targets[id] = Target(
            rect: rect,
            clippedToScroll: clippedToScroll,
            zOrder: zOrder,
            enabled: enabled,
            pointingCursor: pointingCursor
        )
        recompute()
    }

    func unregister(id: String) {
        guard targets.removeValue(forKey: id) != nil else { return }
        if hoveredID == id { recompute() }
    }

    func setEnabled(id: String, enabled: Bool) {
        guard var t = targets[id], t.enabled != enabled else { return }
        t.enabled = enabled
        targets[id] = t
        recompute()
    }

    func setScrollViewport(_ rect: CGRect?) {
        scrollViewport = rect
        recompute()
    }

    func updatePointer(_ localPoint: CGPoint?) {
        lastPointer = localPoint
        recompute()
    }

    func reset() {
        lastPointer = nil
        targets.removeAll()
        scrollViewport = nil
        if hoveredID != nil { hoveredID = nil }
        setPointingCursor(false)
    }

    private func recompute() {
        guard let pt = lastPointer else {
            if hoveredID != nil { hoveredID = nil }
            setPointingCursor(false)
            return
        }

        var bestID: String?
        var bestTarget: Target?

        for (id, t) in targets {
            guard t.enabled, !t.rect.isEmpty, t.rect.contains(pt) else { continue }
            if t.clippedToScroll, let vp = scrollViewport, !vp.contains(pt) { continue }
            if let cur = bestTarget {
                if t.zOrder > cur.zOrder {
                    bestID = id
                    bestTarget = t
                } else if t.zOrder == cur.zOrder {
                    let area = t.rect.width * t.rect.height
                    let curArea = cur.rect.width * cur.rect.height
                    if area < curArea {
                        bestID = id
                        bestTarget = t
                    }
                }
            } else {
                bestID = id
                bestTarget = t
            }
        }

        if hoveredID != bestID {
            hoveredID = bestID
        }
        setPointingCursor(bestTarget?.pointingCursor == true)
    }

    private func setPointingCursor(_ pointing: Bool) {
        guard pointing != holdingPointingCursor else { return }
        holdingPointingCursor = pointing
        if pointing {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }
}

/// Observable view state for the Quick Lookup (⌃⌘E) floating popup.
@MainActor @Observable
final class LookupModel {
    enum Phase: Equatable {
        /// Compact quick-type glass input when ⌃⌘E is pressed with no selection
        /// (or when the user taps Edit/Search in the header).
        case scratchpad
        /// Request in flight before the first renderable section arrives.
        case loading(query: String, direction: LookupDirection, thinking: Bool, retry: Int)
        /// Live progressive streaming updates (dictionary sections or sentence prose).
        case streaming(query: String, entry: LookupEntry)
        /// Complete lookup entry.
        case ready(query: String, entry: LookupEntry)
        /// Recoverable error with optional link to Settings.
        case error(query: String, message: String, settingsPage: Page?)

        var query: String? {
            switch self {
            case .scratchpad: return nil
            case .loading(let q, _, _, _),
                 .streaming(let q, _),
                 .ready(let q, _),
                 .error(let q, _, _):
                return q
            }
        }

        var entry: LookupEntry? {
            switch self {
            case .streaming(_, let e), .ready(_, let e): return e
            default: return nil
            }
        }

        var isStreamingOrLoading: Bool {
            switch self {
            case .loading, .streaming: return true
            default: return false
            }
        }

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }

        var isScratchpad: Bool {
            if case .scratchpad = self { return true }
            return false
        }
    }

    struct HistoryItem: Equatable {
        let query: String
        let entry: LookupEntry
        let surroundingContext: String?
        let forcedDirection: LookupDirection?
    }

    /// Whether the lookup card is currently shown on screen.
    var isVisible = false
    /// Current stage of the card.
    var phase: Phase = .scratchpad
    /// Pinned cards survive outside clicks and Esc, and can be parked anywhere.
    var pinned = false
    /// True when the card opens below the selection (top edge stays locked during growth);
    /// false when flipped above the selection (bottom edge stays locked).
    var anchorBelow = true
    /// Navigation stack for in-card drill-down (clicking a word form or phrase).
    var history: [HistoryItem] = []
    /// Identifier of the item just copied ("primary", "full", or inline item ID).
    var copiedID: String?
    /// Editable query text when in `.scratchpad` mode.
    var scratchpadText = ""
    /// Optional manual direction override when the user clicks the direction badge to flip.
    var forcedDirection: LookupDirection?
    /// In sentence mode, toggles expanding a long muted source strip.
    var sourceExpanded = false
    /// Surrounding text from Accessibility for the active lookup (memory only).
    var surroundingContext: String?
    /// Bumps when the card starts a fresh query so transitions feel crisp.
    var transitionToken = 0
    /// Monotonic token bumped on scratchpad entry to auto-focus the input field.
    var focusScratchpadToken = 0

    /// Observable single-target hover tracker shared by LookupController and LookupView.
    let hover = LookupHoverTracker()

    @ObservationIgnored var onVisibilityChange: ((Bool) -> Void)?
    @ObservationIgnored var onPhaseOrPinChange: (() -> Void)?

    var activeDirection: LookupDirection {
        if let entry = phase.entry { return entry.direction }
        if case .loading(_, let dir, _, _) = phase { return dir }
        if let forcedDirection { return forcedDirection }
        let text = phase.query ?? scratchpadText
        return LookupDirection.optimisticGuess(for: text)
    }

    var primaryCopyText: String? {
        guard let entry = phase.entry else { return nil }
        let text = entry.primaryCopyText
        return text.isEmpty ? nil : text
    }

    var canQuickCopy: Bool {
        guard case .ready = phase else { return false }
        return primaryCopyText != nil
    }
}
