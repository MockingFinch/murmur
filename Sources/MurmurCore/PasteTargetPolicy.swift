import Foundation

/// Platform-agnostic snapshot of a macOS Accessibility (`AXUIElement`) node
/// used to decide whether dictated or rewritten text can be pasted into it.
public struct AXNodeSnapshot: Equatable, Sendable {
    public let role: String?
    public let subrole: String?
    public let isSecure: Bool
    public let hasEditableAncestor: Bool
    public let isSelectedTextSettable: Bool
    public let isValueSettable: Bool
    public let hasTextSelectionOrCaretAttribute: Bool

    public init(
        role: String? = nil,
        subrole: String? = nil,
        isSecure: Bool = false,
        hasEditableAncestor: Bool = false,
        isSelectedTextSettable: Bool = false,
        isValueSettable: Bool = false,
        hasTextSelectionOrCaretAttribute: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.isSecure = isSecure
        self.hasEditableAncestor = hasEditableAncestor
        self.isSelectedTextSettable = isSelectedTextSettable
        self.isValueSettable = isValueSettable
        self.hasTextSelectionOrCaretAttribute = hasTextSelectionOrCaretAttribute
    }
}

/// Outcome of inspecting focus and pointer targets before posting `⌘V`.
public enum PasteDecision: Equatable, Sendable {
    /// The focused element (or its editable container) accepts text.
    case caret
    /// Focus wasn't confirmed editable, so click the editable element under the pointer.
    case pointer
    /// Focus is opaque (e.g., Electron/Chromium webview, canvas, GPU terminal);
    /// post `⌘V` optimistically into the active app.
    case unknown
    /// Focus is definitely non-editable (or secure, or read-only during selection rewrite);
    /// leave text on the clipboard without posting `⌘V`.
    case nowhere
}

/// Pure decision rules for `TextBridge` paste targeting.
///
/// Separates genuinely non-text controls (buttons, lists, sliders) from opaque
/// container roles (`AXWebArea`, `AXWindow`, `AXScrollArea`, etc.) that Electron
/// webviews, Chromium `contenteditable` editors, canvas apps, and GPU terminals
/// routinely report as `AXFocusedUIElement` even while a blinking caret is active.
public enum PasteTargetPolicy {
    public static let textRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
    ]

    public static let textSubroles: Set<String> = [
        "AXSearchField", "AXTextField", "AXTextArea", "AXContentEditable",
    ]

    /// Interactive non-text controls that should never be promoted to editable
    /// merely because they sit visually inside a composite text input or toolbar.
    public static let nonEditableInteractiveControlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXSlider", "AXMenuItem", "AXMenuBarItem", "AXLink", "AXDisclosureTriangle",
        "AXDockItem",
    ]

    /// Controls and data views that never accept typed text when focused directly.
    public static let definitelyNonTextRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXBrowser", "AXRow", "AXCell", "AXGrid",
        "AXImage", "AXButton", "AXMenuItem", "AXMenuBarItem", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXSlider", "AXDockItem",
        "AXLink", "AXToolbar", "AXDisclosureTriangle",
    ]

    /// Container roles that frequently wrap an active text caret without exposing
    /// an editable child node (Electron/VS Code webviews, `contenteditable` editors,
    /// canvas editors, GPU terminals, remote/mirrored displays).
    public static let opaqueContainerRoles: Set<String> = [
        "AXWebArea", "AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup", "AXTabGroup",
    ]

    /// Whether a single Accessibility node directly advertises text editability.
    public static func isDirectlyEditable(_ node: AXNodeSnapshot) -> Bool {
        if node.isSecure { return false }
        if let role = node.role, textRoles.contains(role) { return true }
        if let subrole = node.subrole, textSubroles.contains(subrole) { return true }
        if node.hasEditableAncestor { return true }
        if node.isSelectedTextSettable { return true }
        if node.isValueSettable && node.hasTextSelectionOrCaretAttribute { return true }
        return false
    }

    /// Whether `chain[0]` is editable either directly or through an enclosing
    /// editable container in `chain[1...]` (ordered child → parent).
    public static func isEditableChain(_ chain: [AXNodeSnapshot]) -> Bool {
        guard let leaf = chain.first else { return false }
        if leaf.isSecure { return false }
        if isDirectlyEditable(leaf) { return true }
        if let role = leaf.role, nonEditableInteractiveControlRoles.contains(role) {
            return false
        }
        for ancestor in chain.dropFirst() {
            if ancestor.isSecure { return false }
            if let role = ancestor.role, role == "AXWindow" || role == "AXApplication" {
                break
            }
            if isDirectlyEditable(ancestor) { return true }
        }
        return false
    }

    /// Chooses how to insert text given the focused element's ancestor chain
    /// (child → parent) and whether an editable control was found under the pointer.
    public static func decide(
        focusedChain: [AXNodeSnapshot],
        hasEditablePointerTarget: Bool,
        allowPointerFallback: Bool
    ) -> PasteDecision {
        if isEditableChain(focusedChain) { return .caret }
        if allowPointerFallback && hasEditablePointerTarget { return .pointer }

        guard let focused = focusedChain.first else { return .unknown }
        if focused.isSecure { return .nowhere }
        guard let role = focused.role else { return .unknown }

        if definitelyNonTextRoles.contains(role) { return .nowhere }

        if opaqueContainerRoles.contains(role) {
            // During dictation (`allowPointerFallback == true`), paste optimistically
            // because webviews, Electron/Lexical editors, and GPU terminals often
            // report only the container as focused even with a blinking caret.
            // During selection rewrite (`allowPointerFallback == false`), treat an
            // uneditable web area or document container as read-only so selected
            // webpage/PDF text copies cleanly instead of attempting a bogus replace.
            return allowPointerFallback ? .unknown : .nowhere
        }

        if role == "AXStaticText" {
            guard allowPointerFallback else { return .nowhere }
            // Inside web/Electron views (`AXWebArea`), `contenteditable` text nodes
            // and placeholder overlays often report `AXStaticText`. Native read-only
            // static text labels outside web areas remain `.nowhere`.
            let insideWebArea = focusedChain.dropFirst().contains { $0.role == "AXWebArea" }
            return insideWebArea ? .unknown : .nowhere
        }

        return .unknown
    }
}
