import AppKit
import ApplicationServices
import Carbon.HIToolbox
import MurmurCore

/// Reading what the user selected, and putting text where they type.
///
/// Selection, in order of trust:
/// 1. Accessibility on the focused element of the app in front: its selected
///    text, or the text of its selected range, or (web views, Chromium,
///    Electron) of its selected text marker range. A collapsed range is a
///    caret: definitely no selection, and nothing more is tried.
/// 2. Only when Accessibility cannot tell: a copy probe. The clipboard is
///    saved, ⌘C is sent, and whatever plain text appears is the selection;
///    the clipboard is then put back exactly as it was. Never in password
///    fields or under secure input, never in lists or file browsers, and
///    copied files are ignored.
///
/// Insertion: the text goes on the clipboard. Then it is pasted (⌘V, so the
/// app gets a normal undo step) into the field with the caret, or optionally
/// into a text field under the mouse pointer in the frontmost app. With
/// neither, it is left on the clipboard for the user. When `restoreClipboard`
/// is enabled and pasting succeeds, the previous clipboard is put back once
/// the app has had a moment to read it.
@MainActor
enum TextBridge {
    struct Selection {
        enum Source { case accessibility, copyProbe }
        let text: String
        let pid: pid_t
        let element: AXUIElement?
        let source: Source
    }

    /// Richer selection payload used by Quick Lookup (⌃⌘E): includes exact
    /// screen coordinates (when exposed by Accessibility) and optional
    /// surrounding context for context-aware sense ranking.
    struct LookupSelection {
        let text: String
        /// Selection rect in AppKit screen coordinates (bottom-left origin), if available.
        let bounds: NSRect?
        /// Nearby surrounding text (~120 chars) for sense disambiguation, kept in memory only.
        let surroundingContext: String?
        /// Pointer location at trigger time, used when `bounds` is unavailable.
        let mouseLocation: NSPoint
    }

    enum PasteOutcome: Equatable {
        case pasted
        /// Not typed: left on the clipboard, for the reason given.
        case copied(String)
    }

    // MARK: Focused Screen

    /// The screen holding the frontmost app's focused window, so the floating
    /// capsule appears where the user is actually looking on multi-display setups.
    static func focusedWindowScreen() -> NSScreen? {
        guard let primary = NSScreen.screens.first,
              let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = front.processIdentifier

        if let quartzRect = focusedWindowQuartzRect(pid: pid) {
            let appKitRect = NSRect(
                x: quartzRect.origin.x,
                y: primary.frame.maxY - quartzRect.maxY,
                width: quartzRect.width,
                height: quartzRect.height
            )
            // Pick the display with the largest visible overlap with the focused window.
            var best: (screen: NSScreen, area: CGFloat)?
            for screen in NSScreen.screens {
                let inter = screen.frame.intersection(appKitRect)
                guard !inter.isNull, !inter.isEmpty else { continue }
                let area = inter.width * inter.height
                if best == nil || area > best!.area { best = (screen, area) }
            }
            if let best { return best.screen }
        }
        return nil
    }

    private static func focusedWindowQuartzRect(pid: pid_t) -> CGRect? {
        if AXIsProcessTrusted() {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.15)
            if let win = elementAttribute(app, kAXFocusedWindowAttribute) ?? elementAttribute(app, kAXMainWindowAttribute),
               let pos = pointAttribute(win, kAXPositionAttribute),
               let size = sizeAttribute(win, kAXSizeAttribute),
               size.width > 1, size.height > 1 {
                return CGRect(origin: pos, size: size)
            }
        }
        // Fallback that works without Accessibility: find the frontmost app's top standard window.
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in list {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue, layer == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width > 40, rect.height > 40 else { continue }
            return rect
        }
        return nil
    }

    // MARK: Selection

    static func readSelection() async -> Selection? {
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        AccessibilityBooster.shared.boost(app)

        let element = focusedElement(pid: pid)
        if let element {
            if isSecure(element) { return nil }
            switch probe(element) {
            case .text(let s): return Selection(text: s, pid: pid, element: element, source: .accessibility)
            case .caret: return nil
            case .unknown: break
            }
            if !allowsCopyProbe(element) { return nil }
        }
        if IsSecureEventInputEnabled() { return nil }
        guard let copied = await copyProbe() else { return nil }
        return Selection(text: copied, pid: pid, element: element, source: .copyProbe)
    }

    /// Reads selected text for Quick Lookup (⌃⌘E), along with its on-screen
    /// bounding rect (for anchoring the popup right beside the text) and
    /// optional surrounding text (for context-aware dictionary ranking).
    static func readLookupSelection(includeContext: Bool) async -> LookupSelection? {
        let mouse = NSEvent.mouseLocation
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let pid = app.processIdentifier
        AccessibilityBooster.shared.boost(app)

        let element = focusedElement(pid: pid)
        if let element {
            if isSecure(element) { return nil }
            switch probe(element) {
            case .text(let s):
                let bounds = selectionAppKitBounds(element)
                let ctx = includeContext ? surroundingContext(element, selectedText: s) : nil
                return LookupSelection(text: s, bounds: bounds, surroundingContext: ctx, mouseLocation: mouse)
            case .caret:
                return nil
            case .unknown:
                break
            }
            if !allowsCopyProbe(element) { return nil }
        }
        if IsSecureEventInputEnabled() { return nil }
        guard let copied = await copyProbe() else { return nil }
        let bounds = element.flatMap { selectionAppKitBounds($0) }
        let ctx = includeContext ? element.flatMap { surroundingContext($0, selectedText: copied) } : nil
        return LookupSelection(text: copied, bounds: bounds, surroundingContext: ctx, mouseLocation: mouse)
    }

    /// Queries Accessibility for the screen rect of the active text selection,
    /// converting from Quartz (top-left origin) to AppKit (bottom-left origin).
    private static func selectionAppKitBounds(_ e: AXUIElement) -> NSRect? {
        var quartz: CGRect?
        if let range = selectedRange(e), range.length > 0 {
            var r = range
            if let value = AXValueCreate(.cfRange, &r) {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(e, kAXBoundsForRangeParameterizedAttribute as CFString, value, &out) == .success,
                   let out, CFGetTypeID(out) == AXValueGetTypeID() {
                    var rect = CGRect.zero
                    if AXValueGetValue(out as! AXValue, .cgRect, &rect) { quartz = rect }
                }
            }
        }
        if quartz == nil {
            var marker: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, "AXSelectedTextMarkerRange" as CFString, &marker) == .success, let marker {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(e, "AXBoundsForTextMarkerRange" as CFString, marker, &out) == .success,
                   let out, CFGetTypeID(out) == AXValueGetTypeID() {
                    var rect = CGRect.zero
                    if AXValueGetValue(out as! AXValue, .cgRect, &rect) { quartz = rect }
                }
            }
        }
        guard let q = quartz,
              q.width > 1, q.height > 1,
              q.width < 4000, q.height < 4000,
              let primary = NSScreen.screens.first else { return nil }
        let appKit = NSRect(
            x: q.origin.x,
            y: primary.frame.maxY - q.maxY,
            width: q.width,
            height: q.height
        )
        // Guard against bogus offscreen/zero rects reported by some apps.
        guard NSScreen.screens.contains(where: { !$0.frame.intersection(appKit).isEmpty }) else { return nil }
        return appKit
    }

    /// Reads ~120 characters of surrounding text around a short selection when
    /// Accessibility exposes the element's text value. Kept strictly in memory.
    private static func surroundingContext(_ e: AXUIElement, selectedText: String) -> String? {
        let trimmedSel = selectedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSel.isEmpty, trimmedSel.count <= 160 else { return nil }
        guard let full = stringAttribute(e, kAXValueAttribute), !full.isEmpty else { return nil }

        let nsFull = full as NSString
        let totalLen = nsFull.length
        guard totalLen > trimmedSel.utf16.count + 4 else { return nil }

        let targetRange: NSRange?
        if let cfRange = selectedRange(e), cfRange.location >= 0, cfRange.length > 0,
           cfRange.location + cfRange.length <= totalLen {
            targetRange = NSRange(location: cfRange.location, length: cfRange.length)
        } else if totalLen <= 4000 {
            let first = nsFull.range(of: trimmedSel)
            if first.location != NSNotFound {
                let tailStart = first.location + first.length
                let second = nsFull.range(of: trimmedSel, options: [], range: NSRange(location: tailStart, length: totalLen - tailStart))
                targetRange = second.location == NSNotFound ? first : nil
            } else {
                targetRange = nil
            }
        } else {
            targetRange = nil
        }

        guard let range = targetRange else { return nil }
        let pad = 65
        let start = max(0, range.location - pad)
        let end = min(totalLen, range.location + range.length + pad)
        let window = nsFull.substring(with: NSRange(location: start, length: end - start))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard window.count > trimmedSel.count + 6 else { return nil }
        return window
    }

    /// Whether `selection` is still what is selected, in the same app and
    /// field, so a paste would replace it.
    static func isStillSelected(_ selection: Selection) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == selection.pid else { return false }
        guard let original = selection.element else { return true }
        guard let now = focusedElement(pid: selection.pid) else { return selection.source == .copyProbe }
        guard CFEqual(now, original) else { return false }
        switch probe(now) {
        case .text(let s): return s == selection.text
        case .caret: return false
        case .unknown: return true
        }
    }

    private enum Probe { case text(String), caret, unknown }

    private static func probe(_ e: AXUIElement) -> Probe {
        if let s = stringAttribute(e, kAXSelectedTextAttribute), !s.isEmpty {
            return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .caret : .text(s)
        }
        if let range = selectedRange(e) {
            if range.length == 0 { return .caret }
            var r = range
            if let value = AXValueCreate(.cfRange, &r) {
                var out: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(e, kAXStringForRangeParameterizedAttribute as CFString, value, &out) == .success,
                   let s = out as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return .text(s)
                }
            }
            return .unknown
        }
        var marker: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, "AXSelectedTextMarkerRange" as CFString, &marker) == .success, let marker {
            var out: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(e, "AXStringForTextMarkerRange" as CFString, marker, &out) == .success,
               let s = out as? String {
                return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .caret : .text(s)
            }
        }
        return .unknown
    }

    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        if let e = elementAttribute(app, kAXFocusedUIElementAttribute) { return e }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        if let e = elementAttribute(system, kAXFocusedUIElementAttribute) {
            var elPID: pid_t = 0
            if AXUIElementGetPid(e, &elPID) == .success, elPID == pid {
                return e
            }
        }
        return nil
    }

    private static func isSecure(_ e: AXUIElement) -> Bool {
        stringAttribute(e, kAXSubroleAttribute) == (kAXSecureTextFieldSubrole as String)
    }

    /// Places where ⌘C copies something other than text.
    private static let noProbeRoles: Set<String> = [
        "AXList", "AXOutline", "AXTable", "AXBrowser", "AXRow", "AXCell", "AXGrid", "AXImage",
        "AXButton", "AXMenuItem", "AXMenuBarItem", "AXCheckBox", "AXRadioButton", "AXSlider", "AXDockItem",
    ]

    private static func allowsCopyProbe(_ e: AXUIElement) -> Bool {
        guard let role = stringAttribute(e, kAXRoleAttribute) else { return true }
        return !noProbeRoles.contains(role)
    }

    private static func copyProbe() async -> String? {
        // If modifiers are still held past 300 ms, the user is likely holding
        // the shortcut for push-to-talk rather than tapping to rewrite a selection.
        guard await waitForModifierRelease(timeout: 0.3) else { return nil }
        let pb = NSPasteboard.general
        let saved = Clipboard.snapshot(pb)
        let before = pb.changeCount
        postKey(UInt16(kVK_ANSI_C), flags: .maskCommand)

        var changed = false
        for _ in 0 ..< 25 { // up to 250 ms
            try? await Task.sleep(nanoseconds: 10_000_000)
            if pb.changeCount != before { changed = true; break }
        }
        guard changed else { return nil }
        // Give a lazy app a moment to finish writing every type.
        try? await Task.sleep(nanoseconds: 20_000_000)
        let types = pb.types ?? []
        let isFiles = types.contains(.fileURL) || types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        let text = isFiles ? nil : pb.string(forType: .string)
        Clipboard.restore(pb, saved)
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    // MARK: Insertion

    static func paste(_ text: String, allowPointerFallback: Bool = true, restoreClipboard: Bool = false) async -> PasteOutcome {
        let pb = NSPasteboard.general
        let prior = restoreClipboard ? Clipboard.snapshot(pb) : nil
        Clipboard.put(text)
        let afterPut = pb.changeCount

        guard AXIsProcessTrusted() else {
            return .copied("Murmur isn't allowed to paste yet; see its General page. Paste with ⌘V for now.")
        }
        if IsSecureEventInputEnabled() {
            return .copied("Secure input is on, so Murmur can't type here. Paste with ⌘V.")
        }
        _ = await waitForModifierRelease()

        // Ensure Chromium/Electron apps (and freshly spawned webview renderers)
        // have their accessibility tree woken up before inspecting focus.
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            if AccessibilityBooster.shared.boost(front) {
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }

        var target = findTarget(allowPointerFallback: allowPointerFallback)
        let needsRetry: Bool
        switch target {
        case .unknown, .nowhere: needsRetry = true
        case .caret, .pointer: needsRetry = false
        }
        if needsRetry,
           let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
           AccessibilityBooster.shared.isChromiumBased(front),
           AccessibilityBooster.shared.boost(front, force: true) {
            try? await Task.sleep(nanoseconds: 40_000_000)
            target = findTarget(allowPointerFallback: allowPointerFallback)
        }

        switch target {
        case .caret, .unknown:
            break
        case .pointer(let element, let point):
            guard await focus(element, at: point) else {
                return .copied("Couldn't reach the field under the pointer. Paste with ⌘V.")
            }
        case .nowhere(let diagnostic):
            NSLog("Murmur: paste target .nowhere (%@)", diagnostic)
            return .copied(allowPointerFallback
                           ? "No text field at the cursor or under the pointer. Paste with ⌘V."
                           : "The selected text isn't editable. Paste with ⌘V.")
        }
        postKey(UInt16(kVK_ANSI_V), flags: .maskCommand)
        if let prior {
            // Wait long enough for the target app to consume ⌘V before putting the
            // user's previous clipboard back (only if nothing else wrote to it).
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 240_000_000)
                if pb.changeCount == afterPut {
                    Clipboard.restore(pb, prior)
                }
            }
        }
        return .pasted
    }

    // MARK: Where the text goes

    private enum Target {
        /// The focused element takes text.
        case caret
        /// No caret in a text field, but the pointer is over one in the front app.
        case pointer(AXUIElement, CGPoint)
        /// The app in front doesn't say what has focus: paste and hope, as a person would.
        case unknown
        /// Focus is somewhere that takes no text, and the pointer isn't over a field.
        case nowhere(String)
    }

    private static func findTarget(allowPointerFallback: Bool) -> Target {
        let front = NSWorkspace.shared.frontmostApplication
        let focused = front.flatMap { focusedElement(pid: $0.processIdentifier) }
        let focusedChain = focused.map { snapshotChain(from: $0) } ?? []

        if PasteTargetPolicy.isEditableChain(focusedChain) {
            return .caret
        }

        let pointerHit: (AXUIElement, CGPoint)?
        if allowPointerFallback, let frontPID = front?.processIdentifier {
            pointerHit = editableUnderPointer(inApp: frontPID)
        } else {
            pointerHit = nil
        }

        switch PasteTargetPolicy.decide(
            focusedChain: focusedChain,
            hasEditablePointerTarget: pointerHit != nil,
            allowPointerFallback: allowPointerFallback
        ) {
        case .caret:
            return .caret
        case .pointer:
            if let (element, point) = pointerHit { return .pointer(element, point) }
            return .unknown
        case .unknown:
            return .unknown
        case .nowhere:
            let roles = focusedChain.map { $0.role ?? "nil" }.joined(separator: " -> ")
            let info = "front=\(front?.bundleIdentifier ?? "nil") allowPointer=\(allowPointerFallback) subrole=\(focusedChain.first?.subrole ?? "nil") chain=[\(roles)]"
            return .nowhere(info)
        }
    }

    private static let maxAncestorDepth = 16

    private static func snapshot(_ e: AXUIElement) -> AXNodeSnapshot {
        let role = stringAttribute(e, kAXRoleAttribute)
        let subrole = stringAttribute(e, kAXSubroleAttribute)
        let secure = subrole == (kAXSecureTextFieldSubrole as String)
        if secure {
            return AXNodeSnapshot(role: role, subrole: subrole, isSecure: true)
        }
        if let role, PasteTargetPolicy.textRoles.contains(role) {
            return AXNodeSnapshot(role: role, subrole: subrole)
        }
        if let subrole, PasteTargetPolicy.textSubroles.contains(subrole) {
            return AXNodeSnapshot(role: role, subrole: subrole)
        }
        let hasEditableAncestor =
            elementAttribute(e, "AXEditableAncestor") != nil ||
            elementAttribute(e, "AXHighestEditableAncestor") != nil
        if hasEditableAncestor {
            return AXNodeSnapshot(role: role, subrole: subrole, hasEditableAncestor: true)
        }

        var selSettable: DarwinBoolean = false
        let isSelectedTextSettable =
            AXUIElementIsAttributeSettable(e, kAXSelectedTextAttribute as CFString, &selSettable) == .success &&
            selSettable.boolValue
        if isSelectedTextSettable {
            return AXNodeSnapshot(role: role, subrole: subrole, isSelectedTextSettable: true)
        }

        var valSettable: DarwinBoolean = false
        let isValueSettable =
            AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &valSettable) == .success &&
            valSettable.boolValue
        let hasTextAttr: Bool
        if isValueSettable {
            hasTextAttr =
                selectedRange(e) != nil ||
                hasAttribute(e, "AXSelectedTextMarkerRange") ||
                hasAttribute(e, kAXInsertionPointLineNumberAttribute as String) ||
                hasAttribute(e, kAXNumberOfCharactersAttribute as String)
        } else {
            hasTextAttr = false
        }

        return AXNodeSnapshot(
            role: role,
            subrole: subrole,
            isSecure: false,
            hasEditableAncestor: false,
            isSelectedTextSettable: false,
            isValueSettable: isValueSettable,
            hasTextSelectionOrCaretAttribute: hasTextAttr
        )
    }

    /// Walks child → parent up to `maxAncestorDepth` levels, stopping early as soon
    /// as editability, security, or a top-level document/window boundary is reached.
    private static func snapshotChain(from element: AXUIElement) -> [AXNodeSnapshot] {
        var chain: [AXNodeSnapshot] = []
        var current = element
        let first = snapshot(current)
        chain.append(first)
        if first.isSecure || PasteTargetPolicy.isDirectlyEditable(first) {
            return chain
        }
        if let role = first.role,
           PasteTargetPolicy.nonEditableInteractiveControlRoles.contains(role) ||
           role == "AXWebArea" || role == "AXWindow" || role == "AXApplication" {
            return chain
        }

        for _ in 0 ..< maxAncestorDepth {
            guard let parent = elementAttribute(current, kAXParentAttribute) else { break }
            current = parent
            let snap = snapshot(current)
            chain.append(snap)
            if snap.isSecure || PasteTargetPolicy.isDirectlyEditable(snap) {
                break
            }
            if let role = snap.role, role == "AXWebArea" || role == "AXWindow" || role == "AXApplication" {
                break
            }
        }
        return chain
    }

    /// The text field under the mouse pointer in the frontmost app, with the
    /// point in screen coordinates (top-left origin). Restricting to `frontPID`
    /// prevents accidentally clicking and focusing a background window, while
    /// looking straight through Murmur's own floating overlays (e.g. `HUDPanel`).
    private static func editableUnderPointer(inApp frontPID: pid_t) -> (AXUIElement, CGPoint)? {
        let mouse = NSEvent.mouseLocation
        guard let primary = NSScreen.screens.first else { return nil }
        let point = CGPoint(x: mouse.x, y: primary.frame.maxY - mouse.y)
        let myPID = ProcessInfo.processInfo.processIdentifier

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var hit: AXUIElement?
        var startElement: AXUIElement?
        if AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
           let hit {
            var pid: pid_t = 0
            if AXUIElementGetPid(hit, &pid) == .success {
                if pid == frontPID && pid != myPID {
                    startElement = hit
                } else if pid == myPID {
                    // Pointer sits under Murmur's own HUD/overlay: hit-test frontmost app directly.
                    let appEl = AXUIElementCreateApplication(frontPID)
                    AXUIElementSetMessagingTimeout(appEl, 0.3)
                    var appHit: AXUIElement?
                    if AXUIElementCopyElementAtPosition(appEl, Float(point.x), Float(point.y), &appHit) == .success {
                        startElement = appHit
                    }
                }
            }
        }

        guard var current = startElement else { return nil }
        let first = snapshot(current)
        if first.isSecure { return nil }
        if PasteTargetPolicy.isDirectlyEditable(first) {
            let target = first.hasEditableAncestor
                ? (elementAttribute(current, "AXEditableAncestor") ?? current)
                : current
            return (target, point)
        }
        if let role = first.role, PasteTargetPolicy.nonEditableInteractiveControlRoles.contains(role) {
            return nil
        }
        for _ in 0 ..< maxAncestorDepth {
            guard let parent = elementAttribute(current, kAXParentAttribute) else { break }
            current = parent
            let snap = snapshot(current)
            if snap.isSecure { return nil }
            if PasteTargetPolicy.isDirectlyEditable(snap) {
                let target = snap.hasEditableAncestor
                    ? (elementAttribute(current, "AXEditableAncestor") ?? current)
                    : current
                return (target, point)
            }
            if let role = snap.role, role == "AXWebArea" || role == "AXWindow" || role == "AXApplication" {
                break
            }
        }
        return nil
    }

    /// Gives the field the caret: through Accessibility first, otherwise with
    /// a click where the pointer already is.
    private static func focus(_ element: AXUIElement, at point: CGPoint) async -> Bool {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let inFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if inFront, AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success {
            try? await Task.sleep(nanoseconds: 60_000_000)
            if let now = focusedElement(pid: pid), PasteTargetPolicy.isEditableChain(snapshotChain(from: now)) {
                return true
            }
        }
        click(at: point)
        try? await Task.sleep(nanoseconds: 220_000_000)
        guard let now = focusedElement(pid: pid) else { return true }
        let chain = snapshotChain(from: now)
        return PasteTargetPolicy.decide(
            focusedChain: chain,
            hasEditablePointerTarget: false,
            allowPointerFallback: true
        ) != .nowhere
    }

    private static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    // MARK: Keys

    /// The user's own fingers may still be on ⌃ from the shortcut: a key
    /// sent now would arrive as ⌃⌘V. Wait (briefly) for them to let go.
    /// Returns true if all modifiers were released before `timeout`.
    @discardableResult
    static func waitForModifierRelease(timeout: TimeInterval = 0.6) async -> Bool {
        let mask: CGEventFlags = [.maskControl, .maskCommand, .maskAlternate, .maskShift]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if CGEventSource.flagsState(.combinedSessionState).intersection(mask).isEmpty { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return CGEventSource.flagsState(.combinedSessionState).intersection(mask).isEmpty
    }

    static func postKey(_ key: UInt16, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down) else { continue }
            event.flags = flags
            event.post(tap: .cghidEventTap)
        }
    }

    // MARK: AX helpers

    private static func stringAttribute(_ e: AXUIElement, _ attribute: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let v else { return nil }
        if let s = v as? String { return s }
        if let a = v as? NSAttributedString { return a.string }
        return nil
    }

    private static func elementAttribute(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private static func selectedRange(_ e: AXUIElement) -> CFRange? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXSelectedTextRangeAttribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &range) ? range : nil
    }

    private static func hasAttribute(_ e: AXUIElement, _ attribute: String) -> Bool {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success && v != nil
    }

    private static func pointAttribute(_ e: AXUIElement, _ attribute: String) -> CGPoint? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(v as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    private static func sizeAttribute(_ e: AXUIElement, _ attribute: String) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(v as! AXValue, .cgSize, &sz) ? sz : nil
    }
}

/// The whole clipboard, every item and type, to put back later.
@MainActor
enum Clipboard {
    static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pb.pasteboardItems ?? []).map { item in
            var types: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let d = item.data(forType: t) { types[t] = d } }
            return types
        }
    }

    static func restore(_ pb: NSPasteboard, _ snapshot: [[NSPasteboard.PasteboardType: Data]]) {
        pb.clearContents()
        guard !snapshot.isEmpty else { return }
        pb.writeObjects(snapshot.map { types in
            let item = NSPasteboardItem()
            for (t, d) in types { item.setData(d, forType: t) }
            return item
        })
    }

    /// Puts text on the clipboard to stay: an ordinary copy, which clipboard
    /// managers may keep.
    static func put(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}

/// Chromium and Electron build their accessibility tree only when asked.
/// Asking as an app comes to the front means the tree is there by the
/// time the shortcut is pressed.
@MainActor
final class AccessibilityBooster {
    static let shared = AccessibilityBooster()
    private var boosted = Set<pid_t>()
    private var observers: [NSObjectProtocol] = []

    private static let chromiumBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "org.chromium.Chromium",
        "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser", "company.thebrowser.dia",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "ai.perplexity.comet",
    ]

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { _ = AccessibilityBooster.shared.boost(app) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { _ = AccessibilityBooster.shared.boosted.remove(app.processIdentifier) }
        })
        if let front = NSWorkspace.shared.frontmostApplication { _ = boost(front) }
    }

    /// Asks a Chromium/Electron app to populate its accessibility tree.
    /// Returns `true` when `AXManualAccessibility` was freshly applied (or re-applied
    /// with `force: true`) and succeeded. Failed attempts are never cached so apps
    /// that were still booting on activation will be retried cleanly.
    @discardableResult
    func boost(_ app: NSRunningApplication, force: Bool = false) -> Bool {
        let pid = app.processIdentifier
        guard AXIsProcessTrusted(), isChromiumBased(app) else { return false }
        guard force || !boosted.contains(pid) else { return false }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.3)
        let status = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        if status == .success {
            let inserted = boosted.insert(pid).inserted
            return inserted || force
        }
        return false
    }

    func isChromiumBased(_ app: NSRunningApplication) -> Bool {
        if let id = app.bundleIdentifier, Self.chromiumBrowsers.contains(id) { return true }
        guard let url = app.bundleURL else { return false }
        let frameworks = url.appendingPathComponent("Contents/Frameworks")
        let markers = [
            "Electron Framework.framework",
            "Chromium Embedded Framework.framework",
            "Google Chrome Framework.framework",
        ]
        return markers.contains { FileManager.default.fileExists(atPath: frameworks.appendingPathComponent($0).path) }
    }
}
