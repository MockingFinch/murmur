import Foundation
import Observation
import MurmurCore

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
