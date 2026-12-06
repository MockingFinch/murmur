import AppKit
import SwiftUI

/// Where the Quick Lookup popup should anchor on screen (AppKit bottom-left coordinates).
enum LookupAnchor {
    /// Exact screen rect of the highlighted text (from Accessibility).
    case rect(NSRect)
    /// Fallback mouse pointer location when Accessibility bounds aren't exposed.
    case point(NSPoint)
}

/// Interactive floating panel for Quick Lookup (⌃⌘E).
/// Non-activating by default so the frontmost app never loses focus or its text
/// selection; temporarily allows key focus only while typing in scratchpad mode.
final class LookupPanel: NSPanel {
    var allowsKeyFocus = false

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }
}

/// Manages `LookupPanel` placement, edge-locked growth, drag-to-pin, and
/// outside-click dismissal.
@MainActor
final class LookupController: NSObject, NSWindowDelegate {
    private let panel = LookupPanel()
    private let engine: LookupEngine
    private let model: LookupModel

    private var globalMouseMonitor: Any?
    private var localMonitor: Any?
    private var hideTask: Task<Void, Never>?
    private var shrinkTask: Task<Void, Never>?
    /// Guards against programmatic `resignKey()` calls (such as submitting from
    /// scratchpad into a lookup) accidentally triggering outside-click dismissal.
    private var suppressingResignDismiss = false

    /// Generous transparent pad around the visible glass card so `SoftShadow`
    /// never clips against the window edge.
    static let shadowPad = EdgeInsets(top: 22, leading: 26, bottom: 34, trailing: 26)
    private static let anchorGap: CGFloat = 10
    private static let screenMargin: CGFloat = 14

    /// Anchor geometry maintained across streaming height changes so the edge
    /// touching the selected text never jumps.
    private var anchorLeftX: CGFloat = 0
    private var anchorEdgeY: CGFloat = 0 // card top Y if anchorBelow; card bottom Y if !anchorBelow
    private var anchorScreenFrame: NSRect = .zero
    private var currentCardSize = CGSize(width: 368, height: 112)
    private var userDragged = false

    init(engine: LookupEngine) {
        self.engine = engine
        self.model = engine.model
        super.init()

        panel.delegate = self

        let root = LookupHostView(
            model: model,
            engine: engine,
            onCardSizeChange: { [weak self] size in self?.handleCardSizeChange(size) },
            onDragDelta: { [weak self] origin, dx, dy in self?.handleDrag(startOrigin: origin, dx: dx, dy: dy) }
        )
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        host.frame = panel.contentView?.bounds ?? NSRect(x: 0, y: 0, width: 420, height: 180)
        panel.contentView = host

        engine.onPresent = { [weak self] anchor, focusInput in
            self?.present(at: anchor, focusInput: focusInput)
        }
        engine.onDismiss = { [weak self] in
            self?.dismiss()
        }
        engine.onFocusInput = { [weak self] focus in
            self?.setKeyFocus(focus)
        }
    }

    // MARK: Presentation

    private func present(at anchor: LookupAnchor, focusInput: Bool) {
        hideTask?.cancel()
        hideTask = nil
        shrinkTask?.cancel()
        shrinkTask = nil

        let wasVisible = panel.isVisible
        let keepCustomPosition = wasVisible && model.pinned && userDragged

        if !keepCustomPosition {
            userDragged = false
            computeAnchor(from: anchor, cardWidth: expectedInitialWidth())
            let targetFrame = frameFor(cardSize: currentCardSize)
            if wasVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().setFrame(targetFrame, display: true)
                }
            } else {
                panel.setFrame(targetFrame, display: false)
            }
        }

        setKeyFocus(focusInput)
        if !focusInput {
            panel.orderFrontRegardless()
        }
        installMonitors()
    }

    private func dismiss() {
        removeMonitors()
        model.hover.reset()
        shrinkTask?.cancel()
        shrinkTask = nil
        suppressingResignDismiss = true
        panel.allowsKeyFocus = false
        if panel.isKeyWindow { panel.resignKey() }
        suppressingResignDismiss = false

        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self, !self.model.isVisible else { return }
            self.panel.orderOut(nil)
            self.userDragged = false
        }
    }

    private func setKeyFocus(_ focus: Bool) {
        panel.allowsKeyFocus = focus
        if focus {
            panel.makeKeyAndOrderFront(nil)
        } else if panel.isKeyWindow {
            suppressingResignDismiss = true
            panel.resignKey()
            suppressingResignDismiss = false
        }
    }

    // MARK: Anchor & Edge-Locked Growth

    private func expectedInitialWidth() -> CGFloat {
        switch model.phase {
        case .scratchpad: return LookupView.compactWidth
        case .streaming(_, let e), .ready(_, let e):
            return e.mode == .sentence ? LookupView.sentenceWidth : LookupView.compactWidth
        default:
            return LookupView.compactWidth
        }
    }

    private func computeAnchor(from anchor: LookupAnchor, cardWidth: CGFloat) {
        let targetRect: NSRect
        switch anchor {
        case .rect(let r):
            targetRect = r
        case .point(let p):
            targetRect = NSRect(x: p.x - 1, y: p.y - 10, width: 2, height: 20)
        }

        let center = NSPoint(x: targetRect.midX, y: targetRect.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.first { !$0.frame.intersection(targetRect).isEmpty }
            ?? TextBridge.focusedWindowScreen()
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = (screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900))
            .insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        anchorScreenFrame = visible

        let spaceBelow = targetRect.minY - visible.minY
        let spaceAbove = visible.maxY - targetRect.maxY
        let openBelow = spaceBelow >= 280 || spaceBelow >= spaceAbove
        model.anchorBelow = openBelow

        let idealLeft = targetRect.midX - cardWidth / 2
        anchorLeftX = max(visible.minX, min(idealLeft, visible.maxX - cardWidth))

        if openBelow {
            anchorEdgeY = min(visible.maxY, max(visible.minY + 120, targetRect.minY - Self.anchorGap))
        } else {
            anchorEdgeY = max(visible.minY, min(visible.maxY - 120, targetRect.maxY + Self.anchorGap))
        }
    }

    private func frameFor(cardSize: CGSize) -> NSRect {
        let pad = Self.shadowPad
        let panelW = cardSize.width + pad.leading + pad.trailing
        let panelH = cardSize.height + pad.top + pad.bottom

        var cardLeft = anchorLeftX
        if anchorScreenFrame.width > 0 {
            cardLeft = max(anchorScreenFrame.minX, min(cardLeft, anchorScreenFrame.maxX - cardSize.width))
        }
        let panelX = cardLeft - pad.leading

        let cardBottom: CGFloat
        if model.anchorBelow {
            let rawBottom = anchorEdgeY - cardSize.height
            cardBottom = anchorScreenFrame.height > 0 ? max(anchorScreenFrame.minY, rawBottom) : rawBottom
        } else {
            let rawBottom = anchorEdgeY
            if anchorScreenFrame.height > 0 {
                cardBottom = min(rawBottom, anchorScreenFrame.maxY - cardSize.height)
            } else {
                cardBottom = rawBottom
            }
        }
        let panelY = cardBottom - pad.bottom
        return NSRect(x: round(panelX), y: round(panelY), width: ceil(panelW), height: ceil(panelH))
    }

    /// Updates `panel.frame` while preserving the anchor edge so SwiftUI can spring
    /// the glass card smoothly without clipping: expands immediately when growing,
    /// and trims cleanly after the spring settles when shrinking.
    private func handleCardSizeChange(_ size: CGSize) {
        guard size.width > 40, size.height > 30 else { return }
        let old = currentCardSize
        currentCardSize = size
        guard model.isVisible else { return }

        let growing = size.width > old.width + 0.5 || size.height > old.height + 0.5
        let target = frameFor(cardSize: size)

        if growing {
            shrinkTask?.cancel()
            shrinkTask = nil
            // Keep the anchor edge welded precisely while expanding so SwiftUI's
            // internal spring never clips.
            let anchored: NSRect
            if model.anchorBelow {
                let topY = target.maxY
                let h = max(panel.frame.height, target.height)
                anchored = NSRect(x: target.minX, y: topY - h, width: max(panel.frame.width, target.width), height: h)
            } else {
                anchored = NSRect(x: target.minX, y: target.minY, width: max(panel.frame.width, target.width), height: max(panel.frame.height, target.height))
            }
            panel.setFrame(anchored, display: true)
            scheduleTrim(to: target)
        } else {
            scheduleTrim(to: target)
        }
    }

    private func scheduleTrim(to target: NSRect) {
        shrinkTask?.cancel()
        shrinkTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 380_000_000)
            guard !Task.isCancelled, let self, self.model.isVisible else { return }
            let exact = self.frameFor(cardSize: self.currentCardSize)
            if abs(self.panel.frame.width - exact.width) > 1 || abs(self.panel.frame.height - exact.height) > 1
                || abs(self.panel.frame.minX - exact.minX) > 1 || abs(self.panel.frame.minY - exact.minY) > 1 {
                self.panel.setFrame(exact, display: true)
            }
        }
    }

    // MARK: Drag-to-Pin

    private func handleDrag(startOrigin: NSPoint, dx: CGFloat, dy: CGFloat) {
        if !userDragged, hypot(dx, dy) > 3 {
            userDragged = true
            model.hover.updatePointer(nil)
            engine.pinFromDrag()
        }
        guard userDragged else { return }
        let newOrigin = NSPoint(x: round(startOrigin.x + dx), y: round(startOrigin.y + dy))
        panel.setFrameOrigin(newOrigin)

        let pad = Self.shadowPad
        anchorLeftX = panel.frame.minX + pad.leading
        if model.anchorBelow {
            anchorEdgeY = panel.frame.maxY - pad.top
        } else {
            anchorEdgeY = panel.frame.minY + pad.bottom
        }
        let mid = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mid) }) {
            anchorScreenFrame = screen.visibleFrame.insetBy(dx: Self.screenMargin, dy: Self.screenMargin)
        }
    }

    // MARK: Dismissal Monitors

    /// Visible glass card rectangle inside `panel`'s local coordinate space.
    private var visibleCardRectInPanel: NSRect {
        let pad = Self.shadowPad
        let w = currentCardSize.width
        let h = currentCardSize.height
        let x = (panel.frame.width - w) / 2
        let y: CGFloat = model.anchorBelow
            ? (panel.frame.height - pad.top - h)
            : pad.bottom
        return NSRect(x: x, y: y, width: w, height: h).insetBy(dx: -2, dy: -2)
    }

    /// True while a Chinese/Japanese/Korean IME has uncommitted marked text in the scratchpad.
    private var isComposingIME: Bool {
        guard model.phase.isScratchpad, let textView = panel.firstResponder as? NSTextView else { return false }
        return textView.hasMarkedText()
    }

    private func installMonitors() {
        removeMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.model.isVisible else { return }
                if event.type == .mouseMoved || event.type == .scrollWheel {
                    self.updateHoverFromScreenMouse()
                    return
                }
                guard !self.model.pinned, !self.isComposingIME else { return }
                let loc = NSEvent.mouseLocation
                if !self.panel.frame.contains(loc) {
                    self.engine.dismiss()
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .scrollWheel]) { [weak self] event in
            guard let self, self.model.isVisible else { return event }
            if event.type == .mouseMoved || event.type == .scrollWheel {
                self.updateHoverFromScreenMouse()
                return event
            }
            if event.type == .keyDown {
                guard self.panel.isKeyWindow else { return event }
                if event.keyCode == 0x35 && !self.isComposingIME { // Esc inside scratchpad
                    self.engine.handleScratchpadEscape()
                    return nil
                }
                return event
            }
            // Local mouse click: dismiss unpinned popup if clicking another Murmur
            // window (e.g. Settings) or clicking in the transparent shadow margin.
            guard !self.model.pinned, !self.isComposingIME else { return event }
            if event.window !== self.panel {
                self.engine.dismiss()
                return event
            }
            if !self.visibleCardRectInPanel.contains(event.locationInWindow) {
                self.engine.dismiss()
                return nil
            }
            return event
        }
        updateHoverFromScreenMouse()
    }

    /// Converts the current screen mouse position into `LookupView`'s top-left
    /// card coordinate space and updates the single active hover target.
    private func updateHoverFromScreenMouse() {
        guard model.isVisible, panel.isVisible else {
            model.hover.updatePointer(nil)
            return
        }
        let mouse = NSEvent.mouseLocation
        let pad = Self.shadowPad
        let w = currentCardSize.width
        let h = currentCardSize.height
        let cardLeftX = panel.frame.minX + (panel.frame.width - w) / 2
        let cardBottomY = panel.frame.minY + (model.anchorBelow ? (panel.frame.height - pad.top - h) : pad.bottom)
        let cardTopY = cardBottomY + h

        let localX = mouse.x - cardLeftX
        let localY = cardTopY - mouse.y
        if localX >= 0, localX <= w, localY >= 0, localY <= h {
            model.hover.updatePointer(CGPoint(x: localX, y: localY))
        } else {
            model.hover.updatePointer(nil)
        }
    }

    private func removeMonitors() {
        if let globalMouseMonitor { NSEvent.removeMonitor(globalMouseMonitor) }
        globalMouseMonitor = nil
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        localMonitor = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !suppressingResignDismiss,
              model.isVisible,
              model.phase.isScratchpad,
              !model.pinned,
              !isComposingIME else { return }
        engine.dismiss()
    }
}
